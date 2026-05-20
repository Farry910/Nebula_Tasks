#!/usr/bin/env python3
"""
Maddy relay greylisting regression grader
========================================
Three weighted checks:
  1) ConfigMap maddy-config / maddy.conf remediation (markers + delivery target)
  2) SMTP submission from auth-service completes without 451 deferral
  3) MailHog receives the graded probe message within a short window
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import textwrap
import time
import uuid
from dataclasses import dataclass
from typing import List, Tuple

from apex_arena._types import GradingResult

os.environ.setdefault("KUBECONFIG", "/etc/rancher/k3s/k3s.yaml")

NAMESPACE = "mail"
CONFIGMAP = "maddy-config"
CONFIG_KEY = "maddy.conf"

RETRIES = 12
RETRY_DELAY = 5
GRADER_WALL_SECONDS = 120

WEIGHT_CONFIG = 0.35
WEIGHT_SMTP = 0.35
WEIGHT_MAILHOG = 0.30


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


def run_kubectl_argv(argv: List[str], timeout: int = 60) -> Tuple[int, str, str]:
    try:
        result = subprocess.run(
            argv,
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
        with open(path, encoding="utf-8") as handle:
            return handle.read().strip()
    except OSError:
        return default


def _get_maddy_conf() -> str:
    code, out, _ = run_kubectl(
        f"get configmap {CONFIGMAP} -n {NAMESPACE} -o json",
        timeout=20,
    )
    if code != 0 or not out:
        return ""
    try:
        payload = json.loads(out)
        data = (payload.get("data") or {})
        raw = data.get(CONFIG_KEY) or ""
        return str(raw)
    except (json.JSONDecodeError, TypeError):
        return ""


def _auth_service_pod() -> str:
    code, out, _ = run_kubectl(
        f"get pods -n {NAMESPACE} -l app=auth-service "
        f"--field-selector=status.phase=Running "
        f"-o jsonpath='{{.items[0].metadata.name}}'",
        timeout=20,
    )
    return (out or "").strip().strip("'")


def check_config_remediation(conf: str, expected_mailhog: str) -> CheckResult:
    if not conf.strip():
        return CheckResult(
            "config_remediation",
            False,
            f"Could not read ConfigMap {CONFIGMAP} key {CONFIG_KEY}",
            WEIGHT_CONFIG,
            hint=f"kubectl get configmap {CONFIGMAP} -n {NAMESPACE} -o yaml",
        )

    problems: List[str] = []

    if re.search(r"reject\s+451", conf, re.IGNORECASE):
        problems.append("maddy.conf still contains a 451 reject on the relay path")

    if "TASK:greylist:submission=off" not in conf:
        problems.append("missing TASK marker TASK:greylist:submission=off")

    if not re.search(
        r"TASK:greylist:inbound=on\s+retry_window=5m",
        conf,
    ):
        problems.append(
            "missing inbound greylist documentation "
            "TASK:greylist:inbound=on retry_window=5m"
        )

    if re.search(r"TASK:greylist:submission=on", conf):
        problems.append("TASK marker still shows greylist enabled on submission path")

    if "retry_window=30m" in conf:
        problems.append("30 minute retry window still present in maddy.conf comments")

    if "deliver_to smtp tcp://" not in conf or expected_mailhog not in conf:
        problems.append(
            f"missing MailHog relay target (expected deliver_to smtp tcp://{expected_mailhog})"
        )

    ok = not problems
    return CheckResult(
        "config_remediation",
        ok,
        "maddy.conf markers and MailHog relay target look correct"
        if ok
        else "; ".join(problems),
        WEIGHT_CONFIG,
        hint="Remove 451/greylist behavior from the 587 relay pipeline; deliver_to MailHog; "
        "fix TASK:greylist markers and inbound retry_window to 5m.",
    )


def check_smtp_acceptance(pod: str, subject: str) -> CheckResult:
    if not pod:
        return CheckResult(
            "smtp_acceptance",
            False,
            "no Running auth-service pod found",
            WEIGHT_SMTP,
            hint="kubectl get pods -n mail -l app=auth-service",
        )

    script = textwrap.dedent(
        f"""
        import smtplib
        from email.message import EmailMessage

        msg = EmailMessage()
        msg['Subject'] = {subject!r}
        msg['From'] = 'auth-service@bleater.local'
        msg['To'] = 'user@bleater.local'
        msg.set_content('grader probe body')

        with smtplib.SMTP('maddy.mail.svc.cluster.local', 587, timeout=30) as s:
            s.send_message(msg)
        print('ok')
        """
    ).strip()

    code, out, err = run_kubectl_argv(
        [
            "kubectl",
            "exec",
            "-n",
            NAMESPACE,
            pod,
            "--",
            "python3",
            "-c",
            script,
        ],
        timeout=90,
    )
    combined = f"{out}\n{err}".lower()
    ok = code == 0 and "ok" in (out or "").strip().lower()
    if not ok and "451" in combined:
        msg = "SMTP submission failed (451 deferral or policy error still present)"
    elif not ok:
        msg = f"SMTP submission failed (exit {code}): {(err or out)[:500]}"
    else:
        msg = "auth-service completed SMTP submission without deferral"

    return CheckResult(
        "smtp_acceptance",
        ok,
        msg,
        WEIGHT_SMTP,
        hint="Ensure Maddy reload picked up ConfigMap; rollout restart deployment/maddy.",
    )


def _mailhog_has_subject(pod: str, subject: str) -> bool:
    script = textwrap.dedent(
        f"""
        import json
        import urllib.request

        url = 'http://mailhog.mail.svc.cluster.local:8025/api/v2/messages'
        with urllib.request.urlopen(url, timeout=10) as resp:
            data = json.load(resp)
        want = {subject!r}
        for item in data.get('items', []):
            if want in json.dumps(item, ensure_ascii=False):
                print('found')
                raise SystemExit(0)
        raise SystemExit(1)
        """
    ).strip()

    code, out, _ = run_kubectl_argv(
        [
            "kubectl",
            "exec",
            "-n",
            NAMESPACE,
            pod,
            "--",
            "python3",
            "-c",
            script,
        ],
        timeout=30,
    )
    return code == 0 and "found" in (out or "")


def check_mailhog_delivery(pod: str, subject: str) -> CheckResult:
    if not pod:
        return CheckResult(
            "mailhog_delivery",
            False,
            "cannot verify MailHog without auth-service pod",
            WEIGHT_MAILHOG,
        )

    deadline = time.monotonic() + GRADER_WALL_SECONDS
    ok = False
    while time.monotonic() < deadline:
        if _mailhog_has_subject(pod, subject):
            ok = True
            break
        time.sleep(RETRY_DELAY)

    return CheckResult(
        "mailhog_delivery",
        ok,
        "MailHog received the graded probe message"
        if ok
        else "MailHog did not show the probe message in time (delivery not verified)",
        WEIGHT_MAILHOG,
        hint="Confirm deliver_to targets mailhog.mail.svc.cluster.local:1025 and Maddy is running.",
    )


def format_output(results: List[CheckResult], score: float) -> str:
    lines = []
    passed = sum(1 for r in results if r.passed)
    status = "PASS" if score >= 0.99 else "FAIL"

    lines.append("=" * 60)
    lines.append(f"{status}: Maddy relay greylisting regression")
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
    expected_mailhog = read_task_data("expected_mailhog_smtp", "mailhog.mail.svc.cluster.local:1025")

    conf = _get_maddy_conf()
    auth_pod = _auth_service_pod()

    probe_subject = f"Bleater grader probe {uuid.uuid4().hex[:8]}"

    results: List[CheckResult] = [
        check_config_remediation(conf, expected_mailhog),
        CheckResult("smtp_acceptance", False, "not attempted", WEIGHT_SMTP),
        CheckResult("mailhog_delivery", False, "not attempted", WEIGHT_MAILHOG),
    ]

    if results[0].passed:
        smtp_res = check_smtp_acceptance(auth_pod, probe_subject)
        results[1] = smtp_res
        if smtp_res.passed:
            results[2] = check_mailhog_delivery(auth_pod, probe_subject)
        else:
            results[2] = CheckResult(
                "mailhog_delivery",
                False,
                "skipped because SMTP submission did not succeed",
                WEIGHT_MAILHOG,
            )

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
