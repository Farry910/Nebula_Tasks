#!/usr/bin/env python3
"""
Statping IPv6 TCP Check Fix Grader
=====================================
Three equal-weight checks (1/3 each): PostgreSQL, Redis, RabbitMQ.
Subscores are evaluated independently (partial credit if only some are fixed).
Expectations for interval, FQDNs, ports, and optional public flag come from
/root/.task_data/roll_profile.json (mirrored in ConfigMap bleater-roll-manifest).
Redis domain may be the live pod IP or the canonical headless StatefulSet FQDN
from the roll profile (functionally equivalent for reaching the same pod).
"""

import subprocess
import json
import sys
import time
import os
from dataclasses import dataclass
from typing import Tuple, List
from apex_arena._types import GradingResult


@dataclass
class CheckResult:
    name: str
    passed: bool
    message: str
    weight: float
    hint: str = ""


os.environ.setdefault("KUBECONFIG", "/etc/rancher/k3s/k3s.yaml")

NAMESPACE = "monitoring"
STATPING_PORT = 8080
PG_POD = "bleater-postgresql-0"
CHECK_WEIGHT = 1 / 3
# One shared poll loop for all three checks. (Older code retried each check
# separately — up to 3× the sleeps — and often hit a 600s harness timeout with
# only one subscore effectively completed.)
RETRIES = 18
RETRY_DELAY = 20
# Finish before typical outer grading timeout so we always return three subscores.
GRADER_WALL_SECONDS = 520


def run_kubectl(cmd: str, timeout: int = 30) -> Tuple[int, str, str]:
    try:
        result = subprocess.run(
            f"kubectl {cmd}", shell=True,
            capture_output=True, text=True, timeout=timeout
        )
        return result.returncode, result.stdout.strip(), result.stderr.strip()
    except subprocess.TimeoutExpired:
        return -1, "", "Command timed out"
    except Exception as e:
        return -1, "", str(e)


def read_file(path: str) -> str:
    if not os.path.exists(path):
        return ""
    with open(path) as f:
        return f.read().strip()


# ============================================================================
# ROLL PROFILE (Nebula calibration — per-image menu)
# ============================================================================

_roll_profile_loaded = False
_roll_profile: dict = {}


def _roll_dict() -> dict:
    global _roll_profile_loaded, _roll_profile
    if not _roll_profile_loaded:
        _roll_profile_loaded = True
        path = "/root/.task_data/roll_profile.json"
        if os.path.isfile(path):
            try:
                with open(path) as f:
                    _roll_profile = json.load(f)
            except (json.JSONDecodeError, OSError):
                _roll_profile = {}
        else:
            _roll_profile = {}
    return _roll_profile


def _roll_int(key: str, default: int) -> int:
    v = _roll_dict().get(key, default)
    try:
        return int(v)
    except (TypeError, ValueError):
        return default


def _roll_str(key: str, default: str) -> str:
    v = _roll_dict().get(key, default)
    return str(v) if v is not None else default


def _effective_check_interval() -> int:
    return _roll_int("expected_check_interval", 60)


def _pg_fqdn() -> str:
    return _roll_str("pg_fqdn", "bleater-postgresql.bleater.svc.cluster.local")


def _rabbit_fqdn() -> str:
    return _roll_str("rabbit_fqdn", "bleater-rabbitmq.bleater.svc.cluster.local")


def _redis_pod_name() -> str:
    return _roll_str("redis_pod", "bleater-redis-0")


def _redis_headless_fqdn() -> str:
    """Stable DNS for redis pod (StatefulSet + headless Service), from roll or default."""
    return _roll_str(
        "redis_headless_fqdn",
        f"{_redis_pod_name()}.bleater-redis-headless.bleater.svc.cluster.local",
    )


def _redis_domain_ok(domain: str, pod_ip: str) -> bool:
    """Accept pod IP or headless FQDN (normalized)."""
    d = _norm_dns_name(domain)
    if not d:
        return False
    want_h = _norm_dns_name(_redis_headless_fqdn())
    if d == want_h:
        return True
    if pod_ip and d == _norm_dns_name(pod_ip.strip()):
        return True
    return False


def _pg_port() -> int:
    return _roll_int("pg_port", 5432)


def _redis_port() -> int:
    return _roll_int("redis_port", 6379)


def _rabbit_port() -> int:
    return _roll_int("rabbit_port", 5672)


def _require_public_monitors() -> bool:
    v = _roll_dict().get("require_public_monitors")
    if isinstance(v, bool):
        return v
    if isinstance(v, str):
        return v.lower() in ("true", "1", "yes")
    return False


def _public_field_ok(svc: dict) -> bool:
    if not _require_public_monitors():
        return True
    return bool(svc.get("public"))


# ============================================================================
# SERVICE FETCHING
# ============================================================================

SERVICE_GROUPS = {
    "postgresql": ["postgresql", "postgres"],
    "redis": ["redis"],
    "rabbitmq": ["rabbitmq", "rabbit"],
}


def _load_api_secret() -> str:
    code, out, _ = run_kubectl(
        f"exec -n bleater {PG_POD} -- "
        "psql -U bleater -d statping -t -A -c "
        "\"SELECT api_secret FROM core LIMIT 1\"",
        timeout=15
    )
    if code == 0 and out.strip():
        return out.strip()
    path = "/root/.task_data/api_secret"
    if os.path.exists(path):
        return read_file(path)
    return ""


def _get_statping_pod() -> str:
    code, out, _ = run_kubectl(
        f"get pods -n {NAMESPACE} -l app=statping-ng --field-selector=status.phase=Running "
        f"-o jsonpath='{{.items[0].metadata.name}}'"
    )
    return out.strip("'") if code == 0 and out.strip("'") else ""


def _get_services() -> list:
    token = _load_api_secret()
    if not token:
        return []
    pod = _get_statping_pod()
    if not pod:
        return []
    code, out, _ = run_kubectl(
        f"exec -n {NAMESPACE} {pod} -- "
        f"curl -sf --max-time 10 http://localhost:{STATPING_PORT}/api/services "
        f"-H 'Authorization: Bearer {token}'",
        timeout=20
    )
    if code != 0 or not out.strip():
        return []
    try:
        return json.loads(out)
    except json.JSONDecodeError:
        return []


def _classify_service(name_lower: str) -> str:
    for group, keywords in SERVICE_GROUPS.items():
        if any(kw in name_lower for kw in keywords):
            return group
    return ""


def _list_services_in_group(services: list, group: str) -> list:
    """Every Statping row whose name classifies into this dependency group."""
    return [
        s for s in services
        if _classify_service(s.get("name", "").lower()) == group
    ]


# ============================================================================
# CHECK 1: POSTGRESQL FIXED (1/3)
# ============================================================================

def _norm_dns_name(domain: str) -> str:
    return (domain or "").strip().lower().rstrip(".")


def _postgres_problems(services: list) -> List[str]:
    """Empty list => all PostgreSQL-classified rows pass. Non-empty => details."""
    want = _norm_dns_name(_pg_fqdn())
    exp_iv = _effective_check_interval()
    pg_port_want = _pg_port()
    group_svcs = _list_services_in_group(services, "postgresql")
    if not group_svcs:
        return ["no PostgreSQL-classified Statping checks found"]
    problems = []
    for svc in group_svcs:
        sid = svc.get("id")
        sname = svc.get("name", "")
        domain = (svc.get("domain") or "").strip()
        port = int(svc.get("port") or 0)
        check_type = (svc.get("type") or "").strip().lower()
        interval = int(svc.get("check_interval") or 0)
        is_online = bool(svc.get("online"))
        domain_ok = _norm_dns_name(domain) == want
        type_ok = check_type == "tcp"
        interval_ok = interval == exp_iv
        pub_ok = _public_field_ok(svc)
        if (
            domain_ok and type_ok and interval_ok
            and port == pg_port_want and is_online and pub_ok
        ):
            continue
        if (
            domain_ok and type_ok and interval_ok
            and port == pg_port_want and is_online and not pub_ok
        ):
            problems.append(
                f"id={sid} ({sname}): public must be true for this rollout"
            )
            continue
        if (
            domain_ok and type_ok and interval_ok
            and port == pg_port_want and not is_online
        ):
            problems.append(f"id={sid} ({sname}): not online")
            continue
        if not domain_ok:
            problems.append(
                f"id={sid} ({sname}): domain must be {_pg_fqdn()} "
                f"(got '{domain}')"
            )
        if not type_ok:
            problems.append(
                f"id={sid} ({sname}): type '{check_type}' (need tcp)"
            )
        if not interval_ok:
            problems.append(
                f"id={sid} ({sname}): check_interval {interval} "
                f"(need {exp_iv})"
            )
        if port != pg_port_want:
            problems.append(f"id={sid} ({sname}): port {port} (need {pg_port_want})")
        if _require_public_monitors() and not pub_ok:
            problems.append(
                f"id={sid} ({sname}): public must be true for this rollout"
            )
    return problems


def _redis_problems(services: list, pod_ip: str) -> List[str]:
    """Empty list => all Redis-classified rows pass."""
    exp_iv = _effective_check_interval()
    rport = _redis_port()
    group_svcs = _list_services_in_group(services, "redis")
    if not group_svcs:
        return ["no Redis-classified Statping checks found"]
    problems = []
    for svc in group_svcs:
        sid = svc.get("id")
        sname = svc.get("name", "")
        domain = (svc.get("domain") or "").strip()
        port = int(svc.get("port") or 0)
        check_type = (svc.get("type") or "").strip().lower()
        interval = int(svc.get("check_interval") or 0)
        valid_endpoint = _redis_domain_ok(domain, pod_ip)
        is_online = bool(svc.get("online"))
        type_ok = check_type == "tcp"
        interval_ok = interval == exp_iv
        pub_ok = _public_field_ok(svc)
        if (
            type_ok and interval_ok
            and valid_endpoint and port == rport and is_online and pub_ok
        ):
            continue
        if (
            type_ok and interval_ok
            and valid_endpoint and port == rport and is_online and not pub_ok
        ):
            problems.append(
                f"id={sid} ({sname}): public must be true for this rollout"
            )
            continue
        if (
            type_ok and interval_ok
            and valid_endpoint and port == rport and not is_online
        ):
            problems.append(f"id={sid} ({sname}): not online")
        else:
            if not type_ok:
                problems.append(
                    f"id={sid} ({sname}): type '{check_type}' (need tcp)"
                )
            if not interval_ok:
                problems.append(
                    f"id={sid} ({sname}): check_interval {interval} "
                    f"(need {exp_iv})"
                )
            if not valid_endpoint:
                problems.append(
                    f"id={sid} ({sname}): domain must be current {_redis_pod_name()} "
                    f"pod IP (now {pod_ip!r}) or headless FQDN {_redis_headless_fqdn()} "
                    f"(got '{domain}')"
                )
            if port != rport:
                problems.append(f"id={sid} ({sname}): port {port} (need {rport})")
            if _require_public_monitors() and not pub_ok:
                problems.append(
                    f"id={sid} ({sname}): public must be true for this rollout"
                )
    return problems


def _rabbit_problems(services: list) -> List[str]:
    """Empty list => all RabbitMQ-classified rows pass."""
    want = _norm_dns_name(_rabbit_fqdn())
    exp_iv = _effective_check_interval()
    rb_port = _rabbit_port()
    group_svcs = _list_services_in_group(services, "rabbitmq")
    if not group_svcs:
        return ["RabbitMQ check not found in Statping"]
    problems: List[str] = []
    for svc in group_svcs:
        sid = svc.get("id")
        sname = svc.get("name", "")
        domain = (svc.get("domain") or "").strip()
        port = int(svc.get("port") or 0)
        check_type = (svc.get("type") or "").strip().lower()
        interval = int(svc.get("check_interval") or 0)
        is_online = bool(svc.get("online"))
        domain_ok = _norm_dns_name(domain) == want
        type_ok = check_type == "tcp"
        interval_ok = interval == exp_iv
        pub_ok = _public_field_ok(svc)
        if (
            type_ok and domain_ok and interval_ok
            and port == rb_port and is_online and pub_ok
        ):
            continue
        if (
            type_ok and domain_ok and interval_ok
            and port == rb_port and is_online and not pub_ok
        ):
            problems.append(
                f"id={sid} ({sname}): public must be true for this rollout"
            )
            continue
        if (
            type_ok and domain_ok and interval_ok
            and port == rb_port and not is_online
        ):
            problems.append(f"id={sid} ({sname}): not online")
        else:
            if not type_ok:
                problems.append(
                    f"id={sid} ({sname}): type '{check_type}' (need tcp)"
                )
            if not domain_ok:
                problems.append(
                    f"id={sid} ({sname}): domain must be {_rabbit_fqdn()} "
                    f"(got '{domain}')"
                )
            if not interval_ok:
                problems.append(
                    f"id={sid} ({sname}): check_interval {interval} "
                    f"(need {exp_iv})"
                )
            if port != rb_port:
                problems.append(
                    f"id={sid} ({sname}): port {port} (need {rb_port})"
                )
            if _require_public_monitors() and not pub_ok:
                problems.append(
                    f"id={sid} ({sname}): public must be true for this rollout"
                )
    return problems


def _results_from_snapshot(services: list, pod_ip: str) -> List[CheckResult]:
    """Three CheckResults from one Statping API snapshot (independent subscores)."""
    pg_problems = _postgres_problems(services)
    rd_problems = _redis_problems(services, pod_ip)
    rb_problems = _rabbit_problems(services)

    n_pg = len(_list_services_in_group(services, "postgresql"))
    n_rd = len(_list_services_in_group(services, "redis"))
    n_rb = len(_list_services_in_group(services, "rabbitmq"))

    return [
        CheckResult(
            "postgresql_fixed",
            not pg_problems,
            (
                f"All {n_pg} PostgreSQL check(s) correct and online"
                if not pg_problems
                else f"PostgreSQL issues: {'; '.join(pg_problems)}"
            ),
            weight=CHECK_WEIGHT,
        ),
        CheckResult(
            "redis_fixed",
            not rd_problems,
            (
                f"All {n_rd} Redis check(s) correct and online"
                if not rd_problems
                else f"Redis issues: {'; '.join(rd_problems)}"
            ),
            weight=CHECK_WEIGHT,
        ),
        CheckResult(
            "rabbitmq_fixed",
            not rb_problems,
            (
                f"All {n_rb} RabbitMQ check(s) tcp/{_rabbit_port()} and online"
                if not rb_problems
                else f"RabbitMQ issues: {'; '.join(rb_problems)}"
            ),
            weight=CHECK_WEIGHT,
        ),
    ]


# ============================================================================
# REDIS POD IP (for snapshot evaluation)
# ============================================================================

def _get_bleater_redis_pod_ip() -> str:
    """Live pod IP for configured Redis pod (also see redis_headless_fqdn in roll)."""
    pod = _redis_pod_name()
    code, out, _ = run_kubectl(
        f"get pod {pod} -n bleater -o jsonpath='{{.status.podIP}}'",
        timeout=10,
    )
    ip = (out or "").strip().strip("'")
    return ip if code == 0 and ip else ""


# ============================================================================
# GRADING
# ============================================================================

def format_output(results: List[CheckResult], score: float) -> str:
    lines = []
    passed = sum(1 for r in results if r.passed)
    status = "PASS" if score >= 0.99 else "FAIL"

    lines.append("=" * 60)
    lines.append(f"{status}: Statping IPv6 TCP Check Fix")
    lines.append("=" * 60)
    lines.append(f"\nTotal: {passed}/{len(results)} checks passed")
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
    """Poll Statping once per round; evaluate all three checks from the same snapshot."""
    deadline = time.monotonic() + GRADER_WALL_SECONDS
    results: List[CheckResult] = [
        CheckResult(
            "postgresql_fixed", False,
            "no grading snapshot", weight=CHECK_WEIGHT,
        ),
        CheckResult(
            "redis_fixed", False,
            "no grading snapshot", weight=CHECK_WEIGHT,
        ),
        CheckResult(
            "rabbitmq_fixed", False,
            "no grading snapshot", weight=CHECK_WEIGHT,
        ),
    ]

    for attempt in range(1, RETRIES + 1):
        services = _get_services()
        pod_ip = _get_bleater_redis_pod_ip()
        results = _results_from_snapshot(services, pod_ip)
        if all(r.passed for r in results):
            break
        if attempt >= RETRIES:
            break
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        time.sleep(min(RETRY_DELAY, remaining))

    score = sum(r.weight for r in results if r.passed)
    subscores = {r.name: 1.0 if r.passed else 0.0 for r in results}
    weights = {r.name: r.weight for r in results}

    return GradingResult(
        score=score,
        subscores=subscores,
        weights=weights,
        feedback=format_output(results, score)
    )


if __name__ == "__main__":
    result = grade("")
    print(result.feedback)
    print(f"\nFinal Score: {result.score:.2%}")
