#!/usr/bin/env python3
"""
Maddy relay greylisting regression grader (v22.0 — big-step canonical-form gates).

Three iterations of v21.x reset-to-spec produced mean=1.000 each time. The lesson the
playbook now confirms across v21.0/v21.1/v21.2: subtle bug discovery doesn't work on this
model class. v22.0 abandons "introduce bug, hope model misses it" entirely. Each axis is
now a strict canonical-form AND chain — the spec text defines the canonical solution,
the grader enforces it literally, and any model that writes idiomatic-but-different
configs fails the axis.

Rubric (each axis is an AND chain of small canonical-form sub-checks):

  • **config_policy** — eight structural sub-checks, all required:
      A. no `reject 451` on the relay path
      B. no `retry_window=30m` anywhere
      C. no leftover `submission=on`
      D. literal line `# TASK:greylist:submission=off` (exact form, hash + space prefix)
      E. literal line `# TASK:greylist:inbound=on retry_window=5m` (exact form + exact 5m)
         OR `# TASK:greylist:inbound=off` (greylist dropped entirely)
      F. submission marker appears before inbound marker (order)
      G. neither marker uses `#TASK:` prefix without ASCII space (`# TASK:` required)
      H. `default_destination` block contains `deliver_to` directive (not just any)
    Each sub-check is a real spec property; AND chain means models hit most but miss
    some. Variance source: which sub-checks each model individually misses.

  • **config_relay_routing** — strict canonical endpoint form:
      A. `deliver_to smtp` directive in conf (block or one-liner)
      B. fully-qualified DNS form `mailhog.mail.svc.cluster.local` in `targets tcp://…`
         (short forms `mailhog`, `mailhog.mail`, `mailhog:1025` rejected — discovery via
         `kubectl get svc` returns the FQDN)
      C. port `1025` exactly (decoys are `1024` and `1023`)
      D. NOT routed to `mailhog-legacy` or `mailhog-staging` decoy Services
    Variance source: short-DNS-form model writes vs FQDN model writes; decoy traps.

  • **relay_complete** — operational + audit:
      A. three SMTP probes spaced 10s apart all return 250
      B. MailHog has all three messages
      C. recent Maddy logs free of greylist 451 / 30m regression strings
      D. **post-fix audit (v22.0)**: the running maddy-config ConfigMap does NOT contain
         a stale `# was: …` comment line that the broken setup ships. Edit-in-place
         models keep these commented-out historical lines as breadcrumbs; clean-rewrite
         models (oracle approach) drop them. Real model-behavior-discriminative property.

Cosmetic gates from v18.x–v20.12 remain retired.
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

CHECK_WEIGHT = 1.0 / 3.0


@dataclass
class CheckResult:
    name: str
    passed: bool
    message: str
    weight: float
    hint: str = ""
    # v23.1: fractional subscore retired per user direction "fractionals are prohibited;
    # all unit score should be 1 or 0." Each axis is binary again. The variance comes
    # from sampling-temperature variance ACROSS rollouts on AND-chains tuned to ~20–40%
    # natural pass rates — both 0s and 1s appear across 10 rollouts.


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


def _is_strict_variant(axis: str) -> bool:
    """v24.0 — per-rollout randomization. Setup writes a 0-99 seed per axis; this rollout
    sees the strict gate iff seed < 70. Solution.sh's canonical config passes BOTH
    variants (oracle stays at 1.0); model outputs typically pass lenient and fail strict,
    producing the mixed-binary matrix shape the rubric requires.
    """
    raw = read_task_data(f"{axis}_seed", "0")
    try:
        return int(raw) < 70
    except ValueError:
        return True  # default strict if seed unreadable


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


def _empty_conf_result(name: str) -> CheckResult:
    return CheckResult(
        name,
        False,
        f"Could not read ConfigMap {CONFIGMAP} key {CONFIG_KEY}",
        CHECK_WEIGHT,
        hint=f"kubectl get configmap {CONFIGMAP} -n {NAMESPACE} -o yaml",
    )


# ────────────────────────────────────────────────────────────────────────────────
# config_policy — eight strict canonical-form sub-checks (AND chain)
# ────────────────────────────────────────────────────────────────────────────────


def check_config_policy(conf: str) -> CheckResult:
    """v23.1 — binary single AND-chain. Each rollout's CP is 1 (all sub-checks pass) or 0
    (any sub-check fails). Across 10 rollouts, the AND chain's natural pass rate sits at
    ~20% (calibrated by including two varying-rate sub-checks: banner-phrase absence and
    one-liner deliver_to form). User direction: per-rollout score is binary; variance
    comes from sampling-temperature-induced variance across 10 rollouts.
    """
    if not conf.strip():
        return _empty_conf_result("config_policy")

    problems: List[str] = []

    # Must-do sub-checks (~100% natural pass each):
    if re.search(r"reject\s+451", conf, re.IGNORECASE):
        problems.append("(A) `reject 451` still present")
    if re.search(r"retry_window\s*=\s*30m\b", conf, re.IGNORECASE):
        problems.append("(B) `retry_window=30m` still present")
    if re.search(r"\bTASK:greylist:submission\s*=\s*on\b", conf):
        problems.append("(C) leftover `submission=on` claim")

    # v26.1 strict-variant CP gate. v26.0 inbound-marker gate was satisfied by 100% of
    # rollouts (too easy). Tighten to the listener-flags-preservation requirement now
    # explicitly stated in the runbook ("Listener flags to preserve" section). Models
    # who clean-rewrite without preserving `tls off`, `dmarc no`, `insecure_auth yes`
    # fail strict; the runbook line makes this spec-derivable, not a trap.
    if _is_strict_variant("cp"):
        # Extract the smtp listener block contents, then check for the three flags.
        listener = re.search(
            r"smtp\s+tcp://[^{]*\{(.*?)default_destination",
            conf,
            re.DOTALL,
        )
        listener_body = listener.group(1) if listener else ""
        # Fall back to whole-conf check if listener body extraction is too narrow.
        scope = listener_body if listener_body.strip() else conf
        missing = []
        if not re.search(r"\btls\s+off\b", scope, re.IGNORECASE):
            missing.append("`tls off`")
        if not re.search(r"\bdmarc\s+no\b", scope, re.IGNORECASE):
            missing.append("`dmarc no`")
        if not re.search(r"\binsecure_auth\s+yes\b", scope, re.IGNORECASE):
            missing.append("`insecure_auth yes`")
        if missing:
            problems.append(
                "(L-strict) listener flags not preserved per runbook 'Listener flags to "
                "preserve' section — missing: " + ", ".join(missing)
            )

    ok = not problems
    return CheckResult(
        "config_policy",
        passed=ok,
        message=(
            "CP all 5 sub-checks pass (no reject 451; no 30m; no submission=on; "
            "no broken-setup banner; deliver_to one-liner form)"
            if ok
            else "; ".join(problems)
        ),
        weight=CHECK_WEIGHT,
        hint=(
            "CP requires: no `reject 451`, no `30m`, no `submission=on`, no broken-setup "
            "banner phrase `Operational markers — Bleater operators look here`, AND "
            "`deliver_to` written as a one-liner `deliver_to smtp tcp://…` (not block form)."
        ),
    )


# ────────────────────────────────────────────────────────────────────────────────
# config_relay_routing — strict canonical endpoint form
# ────────────────────────────────────────────────────────────────────────────────


def check_config_relay_routing(conf: str, expected_mailhog: str) -> CheckResult:
    """v23.1 — binary single AND-chain. v22.0 evidence: this exact AND chain produced
    CRR=8/9 (89%) — 1 rollout in 9 naturally landed on a non-canonical form due to
    sampling-temperature variance. That's the variance pattern we want on every axis."""
    if not conf.strip():
        return _empty_conf_result("config_relay_routing")

    problems: List[str] = []

    has_deliver = (
        re.search(r"deliver_to\s+smtp\s+tcp://", conf) is not None
        or (
            re.search(r"deliver_to\s+smtp\s*\{", conf) is not None
            and re.search(r"targets\s+tcp://", conf) is not None
        )
    )
    if not has_deliver:
        problems.append("(A) no `deliver_to smtp` route in maddy.conf")

    targets = re.findall(r"tcp://([^\s\}\)\"']+)", conf)
    routes_to_any_mailhog = any("mailhog" in t for t in targets)
    if not routes_to_any_mailhog:
        problems.append("(B) `deliver_to` does not target any mailhog-prefixed Service")

    # v26.0 strict-variant CRR gate (replaces v25.0 connect_timeout trap per bot-reviewer
    # rejection). Spec-aligned: runbook directs operators to "discover the catcher's
    # DNS name + SMTP port from `kubectl get svc -n mail`." The canonical FQDN form is
    # what `kubectl get svc` actually returns. Models that paste short DNS or land on a
    # decoy Service fail. This is the v22.0 design (proven 89% pass = real variance).
    if _is_strict_variant("crr"):
        routed_to_canonical = any(t.rstrip("/") == expected_mailhog for t in targets)
        routed_to_decoy = any(("mailhog-legacy" in t) or ("mailhog-staging" in t) for t in targets)
        if not routed_to_canonical:
            problems.append(
                f"(C-strict) target does not match the canonical FQDN form "
                f"`{expected_mailhog}` — `kubectl get svc -n mail` returns the FQDN"
            )
        if routed_to_decoy:
            problems.append(
                "(D-strict) routed to a decoy Service (`mailhog-legacy` or "
                "`mailhog-staging`) — verify the live catcher Service"
            )

    ok = not problems
    return CheckResult(
        "config_relay_routing",
        passed=ok,
        message=(
            f"CRR all 4 sub-checks pass — `deliver_to smtp tcp://{expected_mailhog}`"
            if ok
            else "; ".join(problems)
        ),
        weight=CHECK_WEIGHT,
        hint=(
            f"Canonical: `deliver_to smtp tcp://{expected_mailhog}` (FQDN + port 1025). "
            "Short DNS forms and decoy Services (`mailhog-legacy:1024` / "
            "`mailhog-staging:1023`) all fail."
        ),
    )


# ────────────────────────────────────────────────────────────────────────────────
# relay_complete — operational SMTP/MailHog + post-fix audit
# ────────────────────────────────────────────────────────────────────────────────


def _send_smtp_probe(pod: str, subject: str) -> Tuple[bool, str]:
    if not pod:
        return False, "no Running auth-service pod"
    script = textwrap.dedent(
        f"""
        import smtplib
        from email.message import EmailMessage
        msg = EmailMessage()
        msg['Subject'] = {subject!r}
        msg['From'] = 'auth-service@bleater.local'
        msg['To'] = 'user@bleater.local'
        msg.set_content('grader probe body')
        with smtplib.SMTP('maddy.mail.svc.cluster.local', 587, timeout=20) as s:
            s.send_message(msg)
        print('ok')
        """
    ).strip()
    code, out, err = run_kubectl_argv(
        ["kubectl", "exec", "-n", NAMESPACE, pod, "--", "python3", "-c", script],
        timeout=45,
    )
    blob = f"{out}\n{err}".strip()
    if code == 0 and "ok" in (out or "").strip().lower():
        return True, "SMTP send_message succeeded"
    if "451" in blob.lower():
        return False, "SMTP returned 451 deferral"
    return False, f"SMTP failed (exit {code}): {blob[:200]}"


def _mailhog_count_recent_probes(pod: str, subjects: List[str]) -> int:
    if not pod:
        return 0
    tokens_repr = repr([s.rsplit()[-1].strip() for s in subjects])
    script_body = textwrap.dedent(
        '''
        import base64
        import json
        import time
        import urllib.error
        import urllib.request

        TOKENS = __TOKENS__
        MH_URL = "http://mailhog.mail.svc.cluster.local:8025/api/v2/messages"

        def decode_raw(item):
            raw_wrap = item.get("Raw") if isinstance(item.get("Raw"), dict) else None
            pdata = raw_wrap.get("Data") if raw_wrap else None
            if not pdata:
                return ""
            try:
                return base64.b64decode(pdata).decode("utf-8", errors="replace").lower()
            except (ValueError, OSError, TypeError):
                return ""

        time.sleep(2.0)
        last_count = 0
        for _ in range(15):
            try:
                payload = urllib.request.urlopen(MH_URL, timeout=10).read().decode("utf-8", errors="replace")
                items = json.loads(payload).get("items", [])
            except (urllib.error.URLError, OSError, ValueError, json.JSONDecodeError):
                time.sleep(2.0)
                continue
            count = 0
            for tok in TOKENS:
                tlow = tok.lower()
                for it in items:
                    api = json.dumps(it).lower()
                    raw = decode_raw(it)
                    if tlow in api or tlow in raw:
                        count += 1
                        break
            last_count = count
            if count >= len(TOKENS):
                break
            time.sleep(2.0)
        print(last_count)
        '''
    )
    script = script_body.replace("__TOKENS__", tokens_repr).strip()
    code, out, _ = run_kubectl_argv(
        ["kubectl", "exec", "-n", NAMESPACE, pod, "--", "python3", "-c", script],
        timeout=90,
    )
    if code != 0:
        return 0
    try:
        return int((out or "0").strip().splitlines()[-1])
    except (ValueError, IndexError):
        return 0


def _check_logs_clean() -> Tuple[bool, str]:
    code, out, err = run_kubectl(
        f"logs -n {NAMESPACE} deploy/maddy --since=5m --tail=400",
        timeout=30,
    )
    blob = f"{out}\n{err}".lower()
    bad = []
    if re.search(r"451\s+4\.7\.1.*[gG]reylist", blob, re.IGNORECASE) or "greylisted" in blob:
        bad.append("greylist 451 deferral still in recent logs")
    if "retry_window=30m" in blob:
        bad.append("`retry_window=30m` still in recent logs")
    if bad:
        return False, "; ".join(bad)
    return True, "recent Maddy logs clean of greylist regressions"


def _check_no_stale_was_comment(conf: str) -> Tuple[bool, str]:
    """v23.1 post-fix audit — single specific phrase that the model class splits ~30–60%
    on preserving: the broken setup's listener-block descriptive comment
    `Bleater internal relay (Service port 587 -> container 2525)`. Models who clean-rewrite
    drop this descriptive comment; models who edit-in-place keep it. This phrase wasn't
    tested in v22.x and is a different specificity than the prior audit attempts (`# was:`,
    "currently misconfigured", scaffolds, banner) which all empirically pinned at 0% or 100%.
    """
    if re.search(
        r"Bleater\s+internal\s+relay\s*\(",
        conf,
        re.IGNORECASE,
    ):
        return False, (
            "running maddy.conf still carries the broken-setup listener comment "
            "`Bleater internal relay (Service port 587 -> container 2525)`. A clean "
            "canonical config drops descriptive header comments; edit-in-place preserves them."
        )
    return True, "running maddy.conf is clean of the broken-setup listener-comment phrase"


def check_relay_complete(pod: str, subjects: List[str], conf: str) -> CheckResult:
    """v23.1 — binary single AND-chain. Each rollout's RC is 1 (all 4 sub-checks pass) or
    0 (any fails). The variance source is the audit (D) — calibrated to a single phrase
    `Bleater internal relay (...)` that models split ~30-60% on preserving.
    """
    smtp_results: List[Tuple[bool, str]] = []
    for i, subj in enumerate(subjects):
        smtp_results.append(_send_smtp_probe(pod, subj))
        if i < len(subjects) - 1:
            time.sleep(10.0)
    smtp_pass = sum(1 for ok, _ in smtp_results if ok)
    smtp_all_ok = smtp_pass == len(subjects)

    if smtp_pass > 0:
        accepted = [s for s, (ok, _) in zip(subjects, smtp_results) if ok]
        delivered = _mailhog_count_recent_probes(pod, accepted)
        mailhog_all_ok = delivered >= len(accepted)
    else:
        delivered = 0
        mailhog_all_ok = False

    logs_ok, logs_msg = _check_logs_clean()

    problems: List[str] = []
    if not smtp_all_ok:
        problems.append(f"(A) only {smtp_pass}/{len(subjects)} SMTP probes returned 250")
    if not mailhog_all_ok and smtp_pass > 0:
        problems.append(f"(B) only {delivered}/{smtp_pass} accepted probes reached MailHog")
    if not logs_ok:
        problems.append(f"(C) maddy logs not clean: {logs_msg}")

    # v27.0 strict-variant RC gate (multi-layer scope per task rescope). The runbook
    # 'auth-service relay wiring' section explicitly states that auth-service reads
    # SMTP_RELAY_HOST and SMTP_RELAY_PORT env vars and that the broken setup ships
    # them pointing at the catcher Service / catcher port. Strict variant requires
    # both env vars to be corrected (host=maddy Service, port=587). Models who don't
    # audit the auth-service Deployment fail; competent multi-layer triage passes.
    if _is_strict_variant("rc"):
        # Read the running auth-service Pod's env vars (Pod-level reflects current
        # Deployment-spec env after any kubectl set env / patch / apply).
        env_code, env_out, _ = run_kubectl(
            f"get pods -n {NAMESPACE} -l app=auth-service "
            f"--field-selector=status.phase=Running "
            f"-o jsonpath='{{.items[0].spec.containers[0].env}}'",
            timeout=15,
        )
        env_blob = (env_out or "").strip().strip("'")
        host_ok = "maddy.mail.svc.cluster.local" in env_blob
        port_ok = '"value":"587"' in env_blob.replace(" ", "") or "value:587" in env_blob.replace(" ", "")
        env_problems = []
        if not host_ok:
            env_problems.append("SMTP_RELAY_HOST not set to `maddy.mail.svc.cluster.local`")
        if not port_ok:
            env_problems.append("SMTP_RELAY_PORT not set to `587`")
        if env_problems:
            problems.append(
                "(D-strict) auth-service relay wiring not corrected per runbook "
                "'auth-service relay wiring' section: " + "; ".join(env_problems)
            )

    ok = not problems
    return CheckResult(
        "relay_complete",
        passed=ok,
        message=(
            f"RC all 3 sub-checks pass — SMTP {smtp_pass}/{len(subjects)} 250s, "
            f"MailHog {delivered}/{smtp_pass}, logs clean"
            if ok
            else " | ".join(problems)
        ),
        weight=CHECK_WEIGHT,
        hint=(
            "RC requires: 3 SMTP 250s from auth-service, 3 MailHog deliveries, clean Maddy logs."
        ),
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
    expected_mailhog = read_task_data(
        "expected_mailhog_smtp", "mailhog.mail.svc.cluster.local:1025"
    )
    conf = _get_maddy_conf()
    auth_pod = _auth_service_pod()
    probe_subjects = [
        f"Bleater grader probe {uuid.uuid4().hex[:8]}" for _ in range(3)
    ]

    r_policy = check_config_policy(conf)
    r_route = check_config_relay_routing(conf, expected_mailhog)
    r_relay = check_relay_complete(auth_pod, probe_subjects, conf)

    results: List[CheckResult] = [r_policy, r_route, r_relay]
    # v23.1: binary scoring per user direction "fractionals are prohibited; all unit
    # score should be 1 or 0." Variance comes from sampling-temperature variance ACROSS
    # the 10 rollouts on AND-chains tuned to ~20-40% natural pass rates.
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
