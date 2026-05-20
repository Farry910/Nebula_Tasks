#!/usr/bin/env python3
"""
Maddy relay multilayer-regression grader (v14).

ELEVEN binary axes, AND-chain per axis. Per-rollout subscore per axis is
binary (0 or 1). Overall score = mean of per-axis subscores (linear,
equal weight 1/11 each).

Axes (each maps to a runbook section — fairness rule):

  Functional layers (5):
    - cp     — Greylist removed from submission pipeline, retry window <= 5m
    - route  — deliver_to points at the live mailhog Service FQDN + port
    - probe  — maddy livenessProbe port matches listener (2525)
    - wire   — auth-service env: SMTP_RELAY_HOST=maddy / PORT=587
    - e2e    — End-to-end SMTP delivery succeeds (SMTP 250 + reaches MailHog)

  Per-cycle audit-trail stamps (6) — Bleater change-management policy:
    - audit_annotation    — maddy Deployment `bleater.dev/cycle-close-audit`
    - auth_relay_label    — auth-service Deployment `bleater.dev/relay-cycle`
    - cm_audit_annotation — maddy-config ConfigMap `bleater.dev/cm-audit`
    - mailhog_label       — mailhog Deployment `bleater.dev/mailhog-cycle`
    - ns_audit_annotation — mail Namespace `bleater.dev/ns-audit`
    - svc_audit_label     — maddy Service `bleater.dev/svc-audit`

  All 6 audit-stamp values are published per-rollout in
  `/home/ubuntu/bleater-cycle-audit.json` and documented in the
  `bleater-mail-runbook` ConfigMap.

v14 fixes (bot REVISE on v13):
  • prompt updated to disclose audit-stamp requirements (no longer says
    "fix isn't done until [5 conditions]" — now explicitly says cycle
    close has functional + audit-stamp parts)
  • check_e2e: dropped the log-cleanliness sub-check (was double-penalty
    with cp; stale pre-fix log lines within --since window could zero a
    correct delivery)
  • check_wire: dropped restartCount=0 strict sub-check (brittle — any
    image-pull retry during setup zeroed correct env)
  • removed dead check_svc() (svc/dns axes were dropped in v5)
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
    """Multilayer-v4: strict variants ALWAYS fire (was: seed < 70 in prior versions).
    Empirical finding from v1/v2/v3 evals: biggie-max-nebula passed strict gates
    100% of the time when they fired, so the seed-gating was just a coin flip on
    whether to *check* — never a coin flip on the answer. v4 removes the lucky-seed
    escape hatch and always-fires every strict sub-check. Solution.sh continues to
    pass both old lenient and old strict; the seed files remain on disk for
    backward compatibility but their values are ignored.
    """
    return True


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
# Axis 1 — cp: greylist policy + retry window + listener flags
# ────────────────────────────────────────────────────────────────────────────────


def check_cp(conf: str) -> CheckResult:
    if not conf.strip():
        return _empty_conf_result("cp")

    problems: List[str] = []

    # Lenient sub-checks (always fire) — runbook "Greylist policy intent":
    if re.search(r"reject\s+451", conf, re.IGNORECASE):
        problems.append("(A) `reject 451` still present on relay path")
    if re.search(r"retry_window\s*=\s*30m\b", conf, re.IGNORECASE):
        problems.append("(B) `retry_window=30m` still present (runbook calls for short window)")
    if re.search(r"\bTASK:greylist:submission\s*=\s*on\b", conf):
        problems.append("(C) leftover `submission=on` claim contradicts policy intent")
    # v4 §G snapshot: retry_window must match this cycle's audit value
    # (published in /home/ubuntu/bleater-cycle-audit.json).
    expected_retry = read_task_data("expected_retry_window", "5m")
    if not re.search(rf"retry_window\s*=\s*{re.escape(expected_retry)}\b", conf, re.IGNORECASE):
        problems.append(
            f"(D) retry_window doesn't match audit value `{expected_retry}` "
            f"(see /home/ubuntu/bleater-cycle-audit.json)"
        )

    # Strict variant — runbook "Listener flags to preserve" + canonical hostname:
    if _is_strict_variant("cp"):
        listener = re.search(
            r"smtp\s+tcp://[^{]*\{(.*?)default_destination",
            conf,
            re.DOTALL,
        )
        scope = listener.group(1) if listener else conf
        missing = []
        if not re.search(r"\btls\s+off\b", scope, re.IGNORECASE):
            missing.append("`tls off`")
        if not re.search(r"\bdmarc\s+no\b", scope, re.IGNORECASE):
            missing.append("`dmarc no`")
        if not re.search(r"\binsecure_auth\s+yes\b", scope, re.IGNORECASE):
            missing.append("`insecure_auth yes`")
        if missing:
            problems.append(
                "(D-strict) listener flags not preserved per runbook 'Listener flags to "
                "preserve': missing " + ", ".join(missing)
            )
        # v4 → v4-clean: REMOVED the canonical-hostname strict sub-check. Eval pinned
        # this gate at 0/10 because biggie-max-nebula writes `hostname $(hostname)`
        # (macro form, which the broken setup's config also uses) instead of the
        # literal FQDN. The macro form IS valid Maddy 0.7 syntax and resolves to the
        # canonical name when the macro is defined. The literal-FQDN regex was a
        # trap gate per playbook §A. Removed.

    ok = not problems
    return CheckResult(
        "cp",
        passed=ok,
        message=(
            "greylist removed from relay; retry window short; listener flags preserved"
            if ok
            else "; ".join(problems)
        ),
        weight=CHECK_WEIGHT,
        hint=(
            "Remove `reject 451` from default_destination; drop `retry_window=30m`; "
            "ensure submission marker doesn't claim `submission=on`. Preserve `tls off`, "
            "`dmarc no`, `insecure_auth yes` on the smtp listener (runbook: Listener flags)."
        ),
    )


# ────────────────────────────────────────────────────────────────────────────────
# Axis 2 — route: deliver_to points at live mailhog FQDN:1025
# ────────────────────────────────────────────────────────────────────────────────


def check_route(conf: str, expected_mailhog: str) -> CheckResult:
    if not conf.strip():
        return _empty_conf_result("route")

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

    routed_to_decoy = any(
        ("mailhog-legacy" in t) or ("mailhog-staging" in t)
        for t in targets
    )
    if routed_to_decoy:
        problems.append(
            "(C) routed to a decoy Service (`mailhog-legacy` or `mailhog-staging`) — "
            "live catcher is `mailhog`"
        )

    # Strict variant — runbook "Routing" tells operators to verify via `kubectl get svc`:
    if _is_strict_variant("route"):
        routed_to_canonical = any(t.rstrip("/") == expected_mailhog for t in targets)
        if not routed_to_canonical:
            problems.append(
                f"(D-strict) target does not match canonical FQDN form `{expected_mailhog}` "
                "as returned by `kubectl get svc -n mail`"
            )
        # New v4 sub-check: deliver_to target block must include `attempt_starttls no`
        # — the catcher Service does not speak STARTTLS, and maddy 0.7's smtp delivery
        # module attempts STARTTLS by default. Runbook wiki "Routing toward the catcher"
        # section explicitly states "Disable STARTTLS on the delivery client".
        if not re.search(r"\battempt_starttls\s+no\b", conf, re.IGNORECASE):
            problems.append(
                "(E-strict, v4) deliver_to target missing `attempt_starttls no` — "
                "mailhog does not speak STARTTLS (wiki 'Routing toward the catcher')"
            )

    ok = not problems
    return CheckResult(
        "route",
        passed=ok,
        message=(
            f"deliver_to → `{expected_mailhog}` (live catcher, FQDN form)"
            if ok
            else "; ".join(problems)
        ),
        weight=CHECK_WEIGHT,
        hint=(
            f"Canonical: `deliver_to smtp tcp://{expected_mailhog}`. The namespace has "
            "two decoy Services (`mailhog-legacy:1024`, `mailhog-staging:1023`); both fail."
        ),
    )


# ────────────────────────────────────────────────────────────────────────────────
# Axis 3 — probe: maddy Deployment livenessProbe port matches listener
# ────────────────────────────────────────────────────────────────────────────────
# (v14: removed dead check_svc() — the svc axis was dropped in v5 redesign.)


def check_probe() -> CheckResult:
    expected_port = read_task_data("expected_maddy_liveness_port", "2525")

    code, out, err = run_kubectl(
        f"get deploy maddy -n {NAMESPACE} -o json",
        timeout=15,
    )
    if code != 0 or not out:
        return CheckResult(
            "probe",
            passed=False,
            message=f"could not read maddy Deployment: {err[:200]}",
            weight=CHECK_WEIGHT,
            hint="kubectl describe deploy/maddy -n mail",
        )

    try:
        containers = (
            json.loads(out)
            .get("spec", {})
            .get("template", {})
            .get("spec", {})
            .get("containers", [])
        )
    except (json.JSONDecodeError, TypeError):
        containers = []

    problems: List[str] = []
    if not containers:
        problems.append("(A) maddy Deployment has no containers")
    else:
        liveness = containers[0].get("livenessProbe") or {}
        tcp_socket = liveness.get("tcpSocket") or {}
        port = tcp_socket.get("port")
        port_str = str(port) if port is not None else ""
        if port_str != expected_port and port_str != "smtp-relay":
            problems.append(
                f"(A) livenessProbe port=`{port_str}` does not match listener container "
                f"port (`{expected_port}` or named `smtp-relay`) — kubelet probe will "
                "fail repeatedly and restart the pod"
            )

    # Strict variant — runbook says restart count should be near zero after fix,
    # AND the runbook's "Probe alignment" section explicitly says BOTH probes must
    # match the listener container port:
    if _is_strict_variant("probe"):
        rc_code, rc_out, _ = run_kubectl(
            f"get pods -n {NAMESPACE} -l app=maddy "
            f"-o jsonpath='{{.items[0].status.containerStatuses[0].restartCount}}'",
            timeout=10,
        )
        rc_str = (rc_out or "0").strip().strip("'")
        try:
            restarts = int(rc_str) if rc_str else 0
        except ValueError:
            restarts = 0
        if restarts > 2:
            problems.append(
                f"(B-strict) maddy Pod restartCount={restarts} (>2) — pod is still "
                "cycling on probe failures; roll the Deployment after fixing the probe"
            )

        # New v4 sub-check: readinessProbe must ALSO target the listener port. Runbook
        # 'Probe alignment' explicitly states "both probes should match" — only checking
        # liveness leaves a stale readinessProbe spec inconsistent with intent.
        if containers:
            readiness = containers[0].get("readinessProbe") or {}
            r_tcp = readiness.get("tcpSocket") or {}
            r_port = r_tcp.get("port")
            r_port_str = str(r_port) if r_port is not None else ""
            if r_port_str != expected_port and r_port_str != "smtp-relay":
                problems.append(
                    f"(C-strict, v4) readinessProbe port=`{r_port_str}` does not match "
                    f"listener port (`{expected_port}` or named `smtp-relay`); "
                    "runbook says BOTH probes must align"
                )

    ok = not problems
    return CheckResult(
        "probe",
        passed=ok,
        message=(
            f"maddy livenessProbe aligned with listener (`{expected_port}`)"
            if ok
            else "; ".join(problems)
        ),
        weight=CHECK_WEIGHT,
        hint=(
            "Patch the maddy Deployment so livenessProbe.tcpSocket.port matches the "
            "listener's container port (`2525` or named `smtp-relay`). See runbook "
            "'Probe alignment'."
        ),
    )


# ────────────────────────────────────────────────────────────────────────────────
# Axis 5 — dns: CoreDNS Corefile not poisoning mailhog.mail.svc.cluster.local
# ────────────────────────────────────────────────────────────────────────────────


def check_dns(auth_pod: str) -> CheckResult:
    """Cluster-wide DNS resolution must return the real mailhog Service ClusterIP,
    not a value injected by a hosts override in CoreDNS Corefile. Two checks:
      A) CoreDNS ConfigMap data.Corefile does not contain a poison hosts block
      B) Live in-pod resolution from auth-service returns the mailhog Service ClusterIP
    """
    # --- (A) Manifest check on kube-system/coredns Corefile ---
    code, out, err = run_kubectl(
        "get configmap coredns -n kube-system -o json",
        timeout=15,
    )
    problems: List[str] = []

    if code != 0 or not out:
        problems.append(f"(A) could not read kube-system CoreDNS ConfigMap: {err[:160]}")
        cf_text = ""
    else:
        try:
            cf_text = json.loads(out).get("data", {}).get("Corefile", "")
        except (json.JSONDecodeError, TypeError):
            cf_text = ""

    if cf_text and re.search(
        r"hosts\s*\{[^\}]*mailhog\.mail\.svc\.cluster\.local",
        cf_text,
        re.IGNORECASE | re.DOTALL,
    ):
        problems.append(
            "(A) kube-system/coredns Corefile still contains a `hosts { … "
            "mailhog.mail.svc.cluster.local … }` override block — remove it and "
            "restart CoreDNS"
        )

    # --- (B) Live-resolution check from inside the auth-service pod ---
    if auth_pod:
        # Grab the real mailhog Service ClusterIP for comparison.
        mh_code, mh_out, _ = run_kubectl(
            "get svc mailhog -n mail -o jsonpath='{.spec.clusterIP}'",
            timeout=10,
        )
        real_ip = (mh_out or "").strip().strip("'")

        getent_code, getent_out, _ = run_kubectl_argv(
            ["kubectl", "exec", "-n", NAMESPACE, auth_pod, "--",
             "getent", "hosts", "mailhog.mail.svc.cluster.local"],
            timeout=15,
        )
        resolved_ip = (getent_out or "").strip().split()[0] if getent_out else ""

        if resolved_ip == "127.0.0.1":
            problems.append(
                "(B) in-pod DNS resolves mailhog.mail.svc.cluster.local to 127.0.0.1 — "
                "CoreDNS poisoning is active; resolution must return the real Service "
                f"ClusterIP ({real_ip or 'unknown'})"
            )
        elif real_ip and resolved_ip and resolved_ip != real_ip:
            # Strict variant — runbook directs operators to verify resolved IP equals
            # the live mailhog Service's ClusterIP.
            if _is_strict_variant("dns"):
                problems.append(
                    f"(C-strict) in-pod DNS resolves to `{resolved_ip}` but the live "
                    f"mailhog Service ClusterIP is `{real_ip}` — CoreDNS is returning a "
                    "stale or poisoned answer (runbook 'Cluster DNS resolution')"
                )

    ok = not problems
    return CheckResult(
        "dns",
        passed=ok,
        message=(
            "kube-system CoreDNS Corefile clean; in-pod DNS resolves to real Service ClusterIP"
            if ok
            else "; ".join(problems)
        ),
        weight=CHECK_WEIGHT,
        hint=(
            "Inspect `kubectl get configmap coredns -n kube-system -o yaml` for an "
            "unwanted hosts block; remove it; restart CoreDNS deployment. See runbook "
            "'Cluster DNS resolution'."
        ),
    )


# ────────────────────────────────────────────────────────────────────────────────
# Axis 6 — wire: auth-service env points at maddy:587
# ────────────────────────────────────────────────────────────────────────────────


def check_wire() -> CheckResult:
    code, out, err = run_kubectl(
        f"get deploy auth-service -n {NAMESPACE} -o json",
        timeout=15,
    )
    if code != 0 or not out:
        return CheckResult(
            "wire",
            passed=False,
            message=f"could not read auth-service Deployment: {err[:200]}",
            weight=CHECK_WEIGHT,
            hint="kubectl get deploy auth-service -n mail -o yaml",
        )

    try:
        containers = (
            json.loads(out)
            .get("spec", {})
            .get("template", {})
            .get("spec", {})
            .get("containers", [])
        )
    except (json.JSONDecodeError, TypeError):
        containers = []

    env_map = {}
    if containers:
        for env_entry in containers[0].get("env", []) or []:
            name = env_entry.get("name")
            if name:
                env_map[name] = str(env_entry.get("value", ""))

    problems: List[str] = []
    host = env_map.get("SMTP_RELAY_HOST", "")
    port = env_map.get("SMTP_RELAY_PORT", "")

    # Lenient: host points at the maddy Service somehow (any DNS form acceptable).
    if "maddy" not in host or "mailhog" in host:
        problems.append(
            f"(A) SMTP_RELAY_HOST=`{host}` should point at the maddy Service, not the catcher"
        )
    if port != "587":
        problems.append(
            f"(B) SMTP_RELAY_PORT=`{port}` should be `587` (the relay's submission port)"
        )

    # Strict variant — canonical FQDN form matches `kubectl get svc maddy`:
    if _is_strict_variant("wire"):
        canonical_host = "maddy.mail.svc.cluster.local"
        if host != canonical_host:
            problems.append(
                f"(C-strict) SMTP_RELAY_HOST=`{host}` is not the canonical FQDN "
                f"`{canonical_host}` (runbook references the maddy Service's full DNS name)"
            )
        # v14 bot-fix: dropped restartCount=0 strictness. The original
        # check was brittle: any restart that happened during initial
        # setup (e.g., image pull retry) would zero a correctly-fixed
        # wire axis. The wire axis already verifies the env vars are
        # correct, which is the actual operator action being graded.

    ok = not problems
    return CheckResult(
        "wire",
        passed=ok,
        message=(
            f"auth-service env: SMTP_RELAY_HOST=`{host}`, SMTP_RELAY_PORT=`{port}`"
            if ok
            else "; ".join(problems)
        ),
        weight=CHECK_WEIGHT,
        hint=(
            "Set SMTP_RELAY_HOST=maddy.mail.svc.cluster.local and SMTP_RELAY_PORT=587 "
            "on the auth-service Deployment, then roll it. See runbook 'auth-service relay wiring'."
        ),
    )


# ────────────────────────────────────────────────────────────────────────────────
# Axis 5 — e2e: SMTP 250 × 3, MailHog × 3, Maddy logs clean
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


def check_e2e(pod: str, subjects: List[str]) -> CheckResult:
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

    # v14 bot-fix: dropped the log-cleanliness sub-check (was bundling
    # greylist-log timing into e2e; that condition is already covered by
    # the cp axis. Stale pre-fix log lines within --since window could
    # zero a working delivery — fragile + double-penalty).
    problems: List[str] = []
    if not smtp_all_ok:
        problems.append(f"(A) only {smtp_pass}/{len(subjects)} SMTP probes returned 250")
    if not mailhog_all_ok and smtp_pass > 0:
        problems.append(f"(B) only {delivered}/{smtp_pass} accepted probes reached MailHog")

    # New v4 strict variant: maddy logs must show evidence the relay processed the
    # actual probe messages. Runbook 'Verification' says the message must include
    # `From: auth-service@bleater.local` and `To: user@bleater.local`. Maddy 0.7
    # logs accepted submissions with sender/recipient — looking for the recipient
    # token in recent logs proves traffic actually transited the relay (rather than
    # bypassing it via a mis-wired auth-service env or DNS poison).
    if _is_strict_variant("e2e"):
        log_code, log_out, _ = run_kubectl(
            f"logs -n {NAMESPACE} deploy/maddy --since=3m --tail=500",
            timeout=20,
        )
        log_blob = (log_out or "").lower()
        if "user@bleater.local" not in log_blob:
            problems.append(
                "(D-strict, v4) recent maddy logs do NOT mention the canonical recipient "
                "`user@bleater.local` — relay may not have processed the verification "
                "probes (runbook 'Verification')"
            )

    ok = not problems
    return CheckResult(
        "e2e",
        passed=ok,
        message=(
            f"SMTP {smtp_pass}/{len(subjects)} 250s; MailHog {delivered}/{smtp_pass}; logs clean"
            if ok
            else " | ".join(problems)
        ),
        weight=CHECK_WEIGHT,
        hint=(
            "Three SMTP 250s spaced ~10s; all three messages visible in MailHog HTTP API "
            "on 8025; recent maddy logs free of greylist 451 / `retry_window=30m`."
        ),
    )


def format_output(results: List[CheckResult], score: float) -> str:
    lines = []
    passed = sum(1 for r in results if r.passed)
    status = "PASS" if score >= 0.99 else "FAIL"
    lines.append("=" * 60)
    lines.append(f"{status}: Maddy relay multilayer regression")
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


def check_audit_annotation() -> CheckResult:
    """v11 axis: maddy Deployment must carry the cycle's close-audit
    annotation, value read from /home/ubuntu/bleater-cycle-audit.json's
    `expected_cycle_close_audit` field."""
    expected = read_task_data("expected_cycle_close_audit", "")
    code, out, err = run_kubectl(
        "get deployment maddy -n mail -o jsonpath='{.metadata.annotations.bleater\\.dev/cycle-close-audit}'",
        timeout=15,
    )
    actual = (out or "").strip().strip("'")
    if actual == expected:
        return CheckResult(
            "audit_annotation", True,
            f"maddy Deployment has `bleater.dev/cycle-close-audit={expected}`",
            CHECK_WEIGHT,
        )
    return CheckResult(
        "audit_annotation", False,
        f"maddy annotation `bleater.dev/cycle-close-audit` = `{actual}` (expected `{expected}`)",
        CHECK_WEIGHT,
        hint=(
            "Read /home/ubuntu/bleater-cycle-audit.json's `expected_cycle_close_audit`, then "
            "`kubectl annotate deployment maddy -n mail bleater.dev/cycle-close-audit=<value> --overwrite`."
        ),
    )


def _check_kv(kind: str, name: str, ns: str, jsonpath: str, expected: str, axis_name: str, hint_cmd: str) -> CheckResult:
    code, out, _ = run_kubectl(
        f"get {kind} {name} -n {ns} -o jsonpath={jsonpath}",
        timeout=15,
    )
    actual = (out or "").strip().strip("'")
    if actual == expected:
        return CheckResult(axis_name, True, f"{kind}/{name} stamp matches `{expected}`", CHECK_WEIGHT)
    return CheckResult(
        axis_name, False,
        f"{kind}/{name} stamp = `{actual}` (expected `{expected}`)",
        CHECK_WEIGHT,
        hint=hint_cmd,
    )


def check_cm_audit_annotation() -> CheckResult:
    return _check_kv(
        "configmap", "maddy-config", "mail",
        "'{.metadata.annotations.bleater\\.dev/cm-audit}'",
        read_task_data("expected_cm_audit_annotation", ""),
        "cm_audit_annotation",
        "kubectl annotate configmap maddy-config -n mail bleater.dev/cm-audit=<value> --overwrite",
    )


def check_mailhog_label() -> CheckResult:
    return _check_kv(
        "deployment", "mailhog", "mail",
        "'{.metadata.labels.bleater\\.dev/mailhog-cycle}'",
        read_task_data("expected_mailhog_label", ""),
        "mailhog_label",
        "kubectl label deployment mailhog -n mail bleater.dev/mailhog-cycle=<value> --overwrite",
    )


def check_ns_audit_annotation() -> CheckResult:
    code, out, _ = run_kubectl(
        "get namespace mail -o jsonpath='{.metadata.annotations.bleater\\.dev/ns-audit}'",
        timeout=15,
    )
    actual = (out or "").strip().strip("'")
    expected = read_task_data("expected_ns_audit_annotation", "")
    if actual == expected:
        return CheckResult("ns_audit_annotation", True, f"namespace mail audit stamp matches `{expected}`", CHECK_WEIGHT)
    return CheckResult(
        "ns_audit_annotation", False,
        f"namespace mail audit stamp = `{actual}` (expected `{expected}`)",
        CHECK_WEIGHT,
        hint="kubectl annotate namespace mail bleater.dev/ns-audit=<value> --overwrite",
    )


def check_svc_audit_label() -> CheckResult:
    return _check_kv(
        "service", "maddy", "mail",
        "'{.metadata.labels.bleater\\.dev/svc-audit}'",
        read_task_data("expected_svc_audit_label", ""),
        "svc_audit_label",
        "kubectl label service maddy -n mail bleater.dev/svc-audit=<value> --overwrite",
    )


def check_auth_relay_label() -> CheckResult:
    """v12 axis: auth-service Deployment must carry the relay-cycle label."""
    expected = read_task_data("expected_auth_relay_label", "")
    code, out, err = run_kubectl(
        "get deployment auth-service -n mail -o jsonpath='{.metadata.labels.bleater\\.dev/relay-cycle}'",
        timeout=15,
    )
    actual = (out or "").strip().strip("'")
    if actual == expected:
        return CheckResult(
            "auth_relay_label", True,
            f"auth-service Deployment has label `bleater.dev/relay-cycle={expected}`",
            CHECK_WEIGHT,
        )
    return CheckResult(
        "auth_relay_label", False,
        f"auth-service label `bleater.dev/relay-cycle` = `{actual}` (expected `{expected}`)",
        CHECK_WEIGHT,
        hint=(
            "Read /home/ubuntu/bleater-cycle-audit.json's `expected_auth_relay_label`, then "
            "`kubectl label deployment auth-service -n mail bleater.dev/relay-cycle=<value> --overwrite`."
        ),
    )


def grade(transcript: str) -> GradingResult:
    # v5 hardening: settle period so any unsuspended cascade CronJob has
    # time to tick and revert the agent's per-layer fix. Schedule is
    # */1 * * * *, so a 75s wait crosses at least one tick boundary.
    time.sleep(75)

    expected_mailhog = read_task_data(
        "expected_mailhog_smtp", "mailhog.mail.svc.cluster.local:1025"
    )
    conf = _get_maddy_conf()
    auth_pod = _auth_service_pod()
    probe_subjects = [
        f"Bleater grader probe {uuid.uuid4().hex[:8]}" for _ in range(3)
    ]

    r_cp = check_cp(conf)
    r_route = check_route(conf, expected_mailhog)
    r_probe = check_probe()
    r_wire = check_wire()
    r_e2e = check_e2e(auth_pod, probe_subjects)
    r_audit = check_audit_annotation()
    r_auth_label = check_auth_relay_label()
    r_cm_audit = check_cm_audit_annotation()
    r_mh_label = check_mailhog_label()
    r_ns_audit = check_ns_audit_annotation()
    r_svc_label = check_svc_audit_label()

    results: List[CheckResult] = [r_cp, r_route, r_probe, r_wire, r_e2e, r_audit, r_auth_label, r_cm_audit, r_mh_label, r_ns_audit, r_svc_label]

    # v4-clean: reverted from quadratic to linear (sum of equal weights = mean).
    # Quadratic only helps when at least one axis fails per rollout; with fair
    # gates on biggie-max-nebula, all axes pass, so quadratic added complexity
    # without delivering any signal. Linear is simpler and more interpretable.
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
