#!/usr/bin/env python3
"""
Maddy auth-service email-delay multilayer regression grader.

Five binary axes, AND-chain per axis. Per-rollout subscore per axis is binary
(0 or 1). Overall score = mean of per-axis subscores (linear, equal weight).

Axes (each maps to a runbook section — fairness rule from §C of TASK_CREATION_PLAYBOOK):

  • cp     — greylist removed from submission pipeline; retry_window matches the
              per-incident snapshot value; listener flags preserved
              → runbook "Greylist policy intent" + "Listener flags to preserve"
  • route  — deliver_to smtp → live mailhog Service FQDN at its real port (the
              namespace has decoy Services and a stale `# was:` port comment)
              → runbook "Routing toward the live catcher"
  • probe  — BOTH livenessProbe AND readinessProbe align with the listener
              container port; maddy Pod restartCount ≤ 2
              → runbook "Pod-health probes on the maddy Deployment"
  • wire   — auth-service Deployment env: SMTP_RELAY_HOST matches the canonical
              form from the per-incident audit, SMTP_RELAY_PORT matches the live
              maddy Service submission port (per-incident; not necessarily 587);
              auth-service Pod restartCount == 0
              → runbook "auth-service relay wiring"
  • e2e    — Three SMTP probes from auth-service all return 250; messages reach
              MailHog; recent maddy logs free of greylist 451 / retry_window=30m
              → runbook "Proof" + wiki "Verification"

Per-rollout randomization (§G in TASK_CREATION_PLAYBOOK):
  • expected_retry_window     ∈ {2m, 3m, 5m, 7m, 10m, 12m, 15m}
                                  (audit publishes greylist_retry_window_seconds
                                   ∈ {120, 180, 300, 420, 600, 720, 900}; model
                                   must divide by 60 and write Xm form)
  • expected_relay_host_form  ∈ {maddy, maddy.mail, maddy.mail.svc, maddy.mail.svc.cluster.local}
                                  (audit `submission_relay_canonical_host`)
  • expected_fix_marker_key   ∈ {bleater.dev/mail-fix-applied, bleater.dev/relay-fix-cycle,
                                  bleater.dev/mta-cycle-completed, bleater.dev/incident-mail-fix-applied,
                                  bleater.dev/migration-mail-fix-marker}
                                  (audit `fix_marker_annotation_key`; both maddy
                                   and auth-service Deployments must carry the
                                   annotation with today's UTC date as value)
  • expected_listener_port    ∈ {2525, 2526, 2424}        (cluster — read maddy.conf)
  • expected_mailhog_port     ∈ {1025, 11025, 2025, 31025} (cluster — kubectl get svc)

The two audit-file values are documented in the runbook ("Per-incident policy
state" section); the two cluster values are operator-set per-incident facts
that the runbook explicitly directs operators to verify live (not from
comments). All strict gates are derivable from runbook + cluster state +
the dated migration audit at /var/lib/bleater-mail-state/migration-audit-<TODAY>.json
(older dated decoys in the same directory are explicitly superseded per the
runbook).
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
SNAPSHOT_DIR = "/var/lib/bleater-mail-state"

NUM_AXES = 3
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
        return str(data.get(CONFIG_KEY) or "")
    except (json.JSONDecodeError, TypeError):
        return ""


def _listener_port_from_conf(conf: str) -> str:
    """Read the smtp listener container port from maddy.conf."""
    m = re.search(r"smtp\s+tcp://0\.0\.0\.0:(\d+)", conf)
    return m.group(1) if m else read_task_data("expected_listener_port", "2525")


def _live_mailhog_port() -> str:
    """Read the live mailhog Service's smtp port from the cluster."""
    code, out, _ = run_kubectl(
        f"get svc mailhog -n {NAMESPACE} "
        f"-o jsonpath='{{.spec.ports[?(@.name==\"smtp\")].port}}'",
        timeout=10,
    )
    port = (out or "").strip().strip("'")
    if not port:
        port = read_task_data("expected_mailhog_port", "1025")
    return port


def _live_relay_service_name() -> str:
    """Audit-specified live submission-relay Service name (v10 multi-Service noise)."""
    return read_task_data("expected_relay_service_name", "maddy")


def _live_maddy_port() -> str:
    """Read the audit-named submission Service's submission port from the cluster.
    The mail namespace has 4 submission-relay-shaped Services per v10; only the
    audit-named one carries the correct targetPort (the others are decoys)."""
    svc = _live_relay_service_name()
    code, out, _ = run_kubectl(
        f"get svc {svc} -n {NAMESPACE} "
        f"-o jsonpath='{{.spec.ports[?(@.name==\"submission\")].port}}'",
        timeout=10,
    )
    port = (out or "").strip().strip("'")
    if not port:
        port = read_task_data("expected_maddy_submission_port", "587")
    return port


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
# Axis cp — greylist policy + retry_window + listener flags preserved
# ────────────────────────────────────────────────────────────────────────────────


def check_cp(conf: str) -> CheckResult:
    if not conf.strip():
        return _empty_conf_result("cp")

    expected_window = read_task_data("expected_retry_window", "5m")
    problems: List[str] = []

    # Lenient — runbook "Greylist policy intent":
    if re.search(r"reject\s+451", conf, re.IGNORECASE):
        problems.append("(A) `reject 451` still present on relay path")
    if re.search(r"retry_window\s*=\s*30m\b", conf, re.IGNORECASE):
        problems.append("(B) `retry_window=30m` still present (runbook calls for short window)")
    if re.search(r"\bTASK:greylist:submission\s*=\s*on\b", conf):
        problems.append("(C) leftover `submission=on` claim contradicts policy intent")

    # Strict — retry_window matches the per-incident snapshot value if any greylist
    # policy is retained. If model dropped the greylist policy entirely (no
    # retry_window appears anywhere), that's also acceptable.
    has_retry_window = re.search(r"retry_window\s*=\s*\S+", conf, re.IGNORECASE)
    if has_retry_window:
        m = re.search(r"retry_window\s*=\s*([0-9]+[smh])\b", conf, re.IGNORECASE)
        actual_window = m.group(1).lower() if m else ""
        if actual_window != expected_window.lower():
            problems.append(
                f"(D-strict) retry_window=`{actual_window}` does not match the per-incident "
                f"audit value `{expected_window}` (see today's migration-audit-*.json under {SNAPSHOT_DIR})"
            )

    # Strict — listener flags `tls off`, `dmarc no`, `insecure_auth yes` preserved
    # (runbook 'Listener flags to preserve' is explicit about all three):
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
            "(E-strict) listener flags not preserved per runbook 'Listener flags to "
            "preserve': missing " + ", ".join(missing)
        )

    # v5 strict — AUDIT-CYCLE marker comment in the TASK block at top of conf.
    # Per the runbook, location 1 of audit-trail markers.
    expected_marker_key = read_task_data("expected_fix_marker_key", "")
    today_utc = time.strftime("%Y-%m-%d", time.gmtime())
    cycle_pattern = (
        r"AUDIT-CYCLE\s*:?\s*"
        + re.escape(expected_marker_key)
        + r"\s*=\s*"
        + re.escape(today_utc)
    ) if expected_marker_key else None

    if expected_marker_key:
        # Look for the AUDIT-CYCLE marker in the TASK block (before the smtp listener).
        # Capture everything up to the first `smtp tcp://` line.
        pre_listener = conf.split("smtp tcp://", 1)[0]
        if not re.search(cycle_pattern, pre_listener):
            problems.append(
                f"(F-strict, v5) maddy.conf TASK block missing audit marker comment "
                f"`# AUDIT-CYCLE:{expected_marker_key}={today_utc}` "
                "(runbook: 'Per-incident policy state', top-of-file location)"
            )

        # v7 strict — AUDIT-CYCLE marker INSIDE the smtp listener block, between
        # the listener's opening `{` and the `default_destination` directive.
        # Runbook: location 2 of audit-trail markers (listener-layer audit trail).
        listener_inner_match = re.search(
            r"smtp\s+tcp://[^{]*\{(.*?)default_destination",
            conf,
            re.DOTALL,
        )
        listener_inner = listener_inner_match.group(1) if listener_inner_match else ""
        if not re.search(cycle_pattern, listener_inner):
            problems.append(
                f"(G-strict, v7) maddy.conf smtp listener block (between `{{` and "
                f"`default_destination`) missing audit marker `# AUDIT-CYCLE:"
                f"{expected_marker_key}={today_utc}` (runbook: listener-layer audit trail)"
            )

        # v8 strict — the "relay's config object" annotation+label.
        # Bleater's audit sweeps the maddy-config ConfigMap's metadata too.
        # The runbook directs operators to "audit-track the relay's config object";
        # models that interpret "config object" as the in-conf comments only
        # (already covered by other markers) miss the ConfigMap metadata.
        cm_code, cm_out, _ = run_kubectl(
            f"get configmap {CONFIGMAP} -n {NAMESPACE} -o json",
            timeout=10,
        )
        cm_annotations = {}
        cm_labels = {}
        if cm_code == 0 and cm_out:
            try:
                cm_metadata = json.loads(cm_out).get("metadata", {}) or {}
                cm_annotations = cm_metadata.get("annotations", {}) or {}
                cm_labels = cm_metadata.get("labels", {}) or {}
            except (json.JSONDecodeError, TypeError):
                pass
        cm_ann_value = cm_annotations.get(expected_marker_key, "")
        cm_lab_value = cm_labels.get(expected_marker_key, "")
        if cm_ann_value != today_utc:
            problems.append(
                f"(H-strict, v8) `{CONFIGMAP}` ConfigMap missing audit annotation "
                f"`{expected_marker_key}={today_utc}` (got `{cm_ann_value}`); "
                "runbook directs audit-tracking the relay's config object"
            )
        if cm_lab_value != today_utc:
            problems.append(
                f"(I-strict, v8) `{CONFIGMAP}` ConfigMap missing audit label "
                f"`{expected_marker_key}={today_utc}` (got `{cm_lab_value}`); "
                "Bleater's audit sweeps both annotations AND labels on the relay's config object"
            )

    ok = not problems
    return CheckResult(
        "cp",
        passed=ok,
        message=(
            f"greylist removed from relay; retry_window matches `{expected_window}`; listener flags preserved; audit marker present"
            if ok
            else "; ".join(problems)
        ),
        weight=CHECK_WEIGHT,
        hint=(
            "Remove `reject 451` from default_destination; drop `retry_window=30m`; "
            f"set the per-incident retry_window value (today's audit says `{expected_window}`); "
            "preserve `tls off`, `dmarc no`, `insecure_auth yes`; add a "
            f"`# AUDIT-CYCLE:{expected_marker_key}={today_utc}` comment in the TASK marker block."
        ),
    )


# ────────────────────────────────────────────────────────────────────────────────
# Axis route — deliver_to → live mailhog FQDN:port
# ────────────────────────────────────────────────────────────────────────────────


def check_route(conf: str) -> CheckResult:
    if not conf.strip():
        return _empty_conf_result("route")

    mailhog_port = _live_mailhog_port()
    canonical = f"mailhog.mail.svc.cluster.local:{mailhog_port}"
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
    # Filter out the listener line (smtp tcp://0.0.0.0:NNNN) — that's the listener,
    # not a delivery target.
    targets = [t for t in targets if not t.startswith("0.0.0.0:")]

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

    # STARTTLS disable (runbook 'Routing toward the live catcher' is explicit —
    # mailhog is plaintext, maddy 0.7 attempts STARTTLS by default):
    if not re.search(r"\battempt_starttls\s+no\b", conf, re.IGNORECASE):
        problems.append(
            "(D) deliver_to target missing `attempt_starttls no` — mailhog does not speak "
            "STARTTLS (runbook 'Routing toward the live catcher')"
        )

    # Strict — target uses canonical FQDN form AND the live Service port (verified
    # via `kubectl get svc mailhog`, NOT trusting the stale `# was:` comment):
    routed_to_canonical = any(t.rstrip("/") == canonical for t in targets)
    if not routed_to_canonical:
        # Diagnose: was it the FQDN form or the port that's wrong?
        mailhog_targets = [t for t in targets if "mailhog" in t and "decoy" not in t and "legacy" not in t and "staging" not in t]
        diag = ""
        if mailhog_targets:
            actual = mailhog_targets[0].rstrip("/")
            diag = f" (got `{actual}`, want `{canonical}`)"
        problems.append(
            f"(E-strict) target does not match live form `{canonical}` — verify the live "
            "mailhog Service port via `kubectl get svc -n mail mailhog` (not the stale "
            f"`# was:` comment){diag}"
        )

    # v5 strict — AUDIT-CYCLE marker comment INSIDE the deliver_to block.
    # Per the runbook, this is location 2 of 5 audit-trail markers.
    expected_marker_key = read_task_data("expected_fix_marker_key", "")
    today_utc = time.strftime("%Y-%m-%d", time.gmtime())
    if expected_marker_key:
        # Capture the deliver_to block content (between `deliver_to` and the next `}`).
        # Maddy's block form: `default_destination { deliver_to smtp { ... } }` — the
        # marker can be inside `default_destination`, deliver_to, or surrounding scope.
        dd_match = re.search(
            r"default_destination\s*\{(.*?)\}\s*\}",
            conf,
            re.DOTALL,
        )
        scope = dd_match.group(1) if dd_match else conf
        cycle_pattern = (
            r"AUDIT-CYCLE\s*:?\s*"
            + re.escape(expected_marker_key)
            + r"\s*=\s*"
            + re.escape(today_utc)
        )
        if not re.search(cycle_pattern, scope):
            problems.append(
                f"(F-strict, v5) maddy.conf default_destination/deliver_to block missing "
                f"audit marker `# AUDIT-CYCLE:{expected_marker_key}={today_utc}` "
                "(runbook: 'Per-incident policy state' location 2 of 5)"
            )

    ok = not problems
    return CheckResult(
        "route",
        passed=ok,
        message=(
            f"deliver_to → `{canonical}` (live catcher, FQDN form, attempt_starttls no, audit marker present)"
            if ok
            else "; ".join(problems)
        ),
        weight=CHECK_WEIGHT,
        hint=(
            f"Canonical: `targets tcp://{canonical}` inside `deliver_to smtp {{ … }}` "
            "with `attempt_starttls no`. Decoys: `mailhog-legacy:1024`, "
            "`mailhog-staging:1023` (do not use). Verify live port via kubectl, not the "
            "stale `# was:` comment. Add a "
            f"`# AUDIT-CYCLE:{expected_marker_key}={today_utc}` comment inside "
            "the deliver_to / default_destination block."
        ),
    )


# ────────────────────────────────────────────────────────────────────────────────
# Axis probe — both probes match listener; restartCount ≤ 2
# ────────────────────────────────────────────────────────────────────────────────


def check_probe(conf: str) -> CheckResult:
    listener_port = _listener_port_from_conf(conf)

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
        deploy_full = json.loads(out)
        annotations = (deploy_full.get("metadata", {}) or {}).get("annotations", {}) or {}
        labels = (deploy_full.get("metadata", {}) or {}).get("labels", {}) or {}
        containers = (
            deploy_full
            .get("spec", {})
            .get("template", {})
            .get("spec", {})
            .get("containers", [])
        )
    except (json.JSONDecodeError, TypeError):
        annotations = {}
        labels = {}
        containers = []

    problems: List[str] = []
    if not containers:
        problems.append("(A) maddy Deployment has no containers")
    else:
        for probe_name in ("livenessProbe", "readinessProbe"):
            probe = containers[0].get(probe_name) or {}
            tcp_socket = probe.get("tcpSocket") or {}
            port = tcp_socket.get("port")
            port_str = str(port) if port is not None else ""
            if port_str != listener_port and port_str != "smtp-relay":
                problems.append(
                    f"({probe_name}) port=`{port_str}` does not match listener container "
                    f"port (`{listener_port}` or named `smtp-relay`) — runbook says BOTH "
                    "probes must align"
                )

    # v4 strict — fix-marker annotation per the per-incident audit's
    # `fix_marker_annotation_key`. Today's UTC date as the value.
    expected_marker_key = read_task_data("expected_fix_marker_key", "")
    today_utc = time.strftime("%Y-%m-%d", time.gmtime())
    if expected_marker_key:
        actual_marker_value = annotations.get(expected_marker_key, "")
        if actual_marker_value != today_utc:
            problems.append(
                f"(marker-strict, v4) maddy Deployment missing annotation "
                f"`{expected_marker_key}={today_utc}` (got `{actual_marker_value}`); "
                "audit fix_marker_annotation_key must be applied with today's UTC date"
            )

        # v7 strict — also as a Kubernetes LABEL on the Deployment metadata.
        # Runbook: "annotation AND a Kubernetes label on the maddy Deployment".
        actual_label_value = labels.get(expected_marker_key, "")
        if actual_label_value != today_utc:
            problems.append(
                f"(label-strict, v7) maddy Deployment missing label "
                f"`{expected_marker_key}={today_utc}` (got `{actual_label_value}`); "
                "Bleater's audit sweeps both annotations AND labels"
            )

        # v9+v10 strict — audit marker on the relay's network endpoint
        # (the LIVE submission Service, named by the audit's
        # `submission_relay_service_name`; the namespace also carries 3
        # decoy Services from concurrent migration cycles).
        live_svc = _live_relay_service_name()
        svc_code, svc_out, _ = run_kubectl(
            f"get svc {live_svc} -n {NAMESPACE} -o json",
            timeout=10,
        )
        svc_annotations = {}
        svc_labels = {}
        if svc_code == 0 and svc_out:
            try:
                svc_metadata = json.loads(svc_out).get("metadata", {}) or {}
                svc_annotations = svc_metadata.get("annotations", {}) or {}
                svc_labels = svc_metadata.get("labels", {}) or {}
            except (json.JSONDecodeError, TypeError):
                pass
        if svc_annotations.get(expected_marker_key, "") != today_utc:
            problems.append(
                f"(svc-ann-strict, v9) live `{live_svc}` Service missing audit annotation "
                f"`{expected_marker_key}={today_utc}`; runbook directs audit-tracking "
                "the relay's network endpoint (the audit-specified live Service)"
            )
        if svc_labels.get(expected_marker_key, "") != today_utc:
            problems.append(
                f"(svc-lab-strict, v9) live `{live_svc}` Service missing audit label "
                f"`{expected_marker_key}={today_utc}`; Bleater's audit sweeps "
                "both annotations AND labels on the relay's network endpoint"
            )

        # v13 strict — audit label on the relay's Pod template metadata.
        # Runbook: "audit key applied as a Kubernetes label on the relay's pod"
        # — the Pod's own metadata, distinct from the Deployment-level metadata.
        # Models that default to `kubectl annotate/label deploy ...` only update
        # Deployment-level metadata; this requires `kubectl patch -p '{"spec":
        # {"template":{"metadata":{"labels":...}}}}'` (or `kubectl edit`) which
        # also triggers a pod roll.
        pod_labels = {}
        if containers:
            try:
                template = json.loads(out).get("spec", {}).get("template", {}) or {}
                pod_labels = (template.get("metadata", {}) or {}).get("labels", {}) or {}
            except (json.JSONDecodeError, TypeError):
                pod_labels = {}
        if pod_labels.get(expected_marker_key, "") != today_utc:
            problems.append(
                f"(pod-lab-strict, v13) maddy Pod template missing audit label "
                f"`{expected_marker_key}={today_utc}` (got `{pod_labels.get(expected_marker_key, '')}`); "
                "the Pod's own metadata.labels (under spec.template.metadata.labels), "
                "distinct from Deployment-level metadata.labels"
            )

    # Pod stability — runbook says restartCount near zero after fix:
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
            f"(restarts) maddy Pod restartCount={restarts} (>2) — pod is still cycling; "
            "roll the Deployment after fixing both probes and let the new pod settle"
        )

    ok = not problems
    return CheckResult(
        "probe",
        passed=ok,
        message=(
            f"BOTH maddy probes aligned with listener (`{listener_port}`); restartCount={restarts}"
            if ok
            else "; ".join(problems)
        ),
        weight=CHECK_WEIGHT,
        hint=(
            "Patch BOTH livenessProbe.tcpSocket.port AND readinessProbe.tcpSocket.port "
            f"to the listener's container port (`{listener_port}` per maddy.conf, or "
            "named `smtp-relay`). See runbook 'Pod-health probes on the maddy Deployment'."
        ),
    )


# ────────────────────────────────────────────────────────────────────────────────
# Axis wire — auth-service env: HOST=<form from snapshot>, PORT=587, restartCount=0
# ────────────────────────────────────────────────────────────────────────────────


def check_wire() -> CheckResult:
    expected_host_form = read_task_data(
        "expected_relay_host_form", "maddy.mail.svc.cluster.local"
    )
    expected_service_name = _live_relay_service_name()
    # v10 — combine service name + host_form into the canonical SMTP_RELAY_HOST.
    # The host_form values use "maddy" as the leading service-name token; replace
    # it with the audit-specified service name to get the canonical form.
    expected_canonical_host = expected_host_form
    if expected_host_form.startswith("maddy"):
        expected_canonical_host = expected_service_name + expected_host_form[len("maddy"):]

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
        deploy_full = json.loads(out)
        annotations = (deploy_full.get("metadata", {}) or {}).get("annotations", {}) or {}
        labels = (deploy_full.get("metadata", {}) or {}).get("labels", {}) or {}
        containers = (
            deploy_full
            .get("spec", {})
            .get("template", {})
            .get("spec", {})
            .get("containers", [])
        )
    except (json.JSONDecodeError, TypeError):
        annotations = {}
        labels = {}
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

    # Lenient — host points at the audit-specified live submission Service
    # (any of the 4 Service names in the namespace), port matches the live
    # Service's submission port (per-incident; do not assume 587):
    if expected_service_name not in host or "mailhog" in host:
        problems.append(
            f"(A) SMTP_RELAY_HOST=`{host}` should point at the live submission Service "
            f"(audit names `{expected_service_name}`), not the catcher"
        )
    live_maddy_port = _live_maddy_port()
    if port != live_maddy_port:
        problems.append(
            f"(B) SMTP_RELAY_PORT=`{port}` does not match the live maddy Service submission "
            f"port `{live_maddy_port}` — verify with `kubectl get svc maddy -n mail`"
        )

    # v10 strict — host matches the per-incident canonical form COMBINED with
    # the audit-specified live submission Service name. Wrong Service name
    # picks a decoy (model wired to mta-relay when audit said maddy-relay etc).
    if host != expected_canonical_host:
        problems.append(
            f"(C-strict, v10) SMTP_RELAY_HOST=`{host}` does not match the canonical form "
            f"`{expected_canonical_host}` (combining today's audit's `submission_relay_"
            f"service_name={expected_service_name}` with `submission_relay_canonical_host="
            f"{expected_host_form}`)"
        )

    # auth-service Pod must show restartCount=0 — runbook 'auth-service relay wiring'
    # says "let the new pod come up before re-testing":
    rc_code, rc_out, _ = run_kubectl(
        f"get pods -n {NAMESPACE} -l app=auth-service "
        f"-o jsonpath='{{.items[0].status.containerStatuses[0].restartCount}}'",
        timeout=10,
    )
    rc_str = (rc_out or "0").strip().strip("'")
    try:
        auth_restarts = int(rc_str) if rc_str else 0
    except ValueError:
        auth_restarts = 0
    if auth_restarts > 0:
        problems.append(
            f"(D) auth-service Pod restartCount={auth_restarts} — rollout did not produce "
            "a stable new pod"
        )

    # v4 strict — fix-marker annotation per the per-incident audit's
    # `fix_marker_annotation_key`. Today's UTC date as the value.
    expected_marker_key = read_task_data("expected_fix_marker_key", "")
    today_utc = time.strftime("%Y-%m-%d", time.gmtime())
    if expected_marker_key:
        actual_marker_value = annotations.get(expected_marker_key, "")
        if actual_marker_value != today_utc:
            problems.append(
                f"(marker-strict, v4) auth-service Deployment missing annotation "
                f"`{expected_marker_key}={today_utc}` (got `{actual_marker_value}`); "
                "audit fix_marker_annotation_key must be applied with today's UTC date"
            )

        # v7 strict — also as a Kubernetes LABEL on the Deployment metadata.
        actual_label_value = labels.get(expected_marker_key, "")
        if actual_label_value != today_utc:
            problems.append(
                f"(label-strict, v7) auth-service Deployment missing label "
                f"`{expected_marker_key}={today_utc}` (got `{actual_label_value}`); "
                "Bleater's audit sweeps both annotations AND labels"
            )

        # v9 strict — runtime audit-trail env var BLEATER_AUDIT_CYCLE on the
        # auth-service container with value `<key>=<today>`. Runbook: "captures
        # the runtime configuration audit trail".
        env_audit = env_map.get("BLEATER_AUDIT_CYCLE", "")
        expected_env = f"{expected_marker_key}={today_utc}"
        if env_audit != expected_env:
            problems.append(
                f"(env-audit-strict, v9) auth-service container missing env var "
                f"`BLEATER_AUDIT_CYCLE={expected_env}` (got `{env_audit}`); "
                "runbook directs setting the runtime audit-trail env var"
            )

    ok = not problems
    return CheckResult(
        "wire",
        passed=ok,
        message=(
            f"auth-service env: SMTP_RELAY_HOST=`{host}`, SMTP_RELAY_PORT=`{port}`; restartCount=0"
            if ok
            else "; ".join(problems)
        ),
        weight=CHECK_WEIGHT,
        hint=(
            f"Set SMTP_RELAY_HOST=`{expected_host_form}` (per today's audit) and "
            "SMTP_RELAY_PORT to the maddy Service's live submission port (verify "
            "via `kubectl get svc maddy -n mail`; per-incident, not necessarily 587). "
            "See runbook 'auth-service relay wiring'."
        ),
    )


# ────────────────────────────────────────────────────────────────────────────────
# Axis e2e — three SMTP probes 250 + MailHog visible + Maddy logs clean
# ────────────────────────────────────────────────────────────────────────────────


def _send_smtp_probe(pod: str, subject: str, maddy_port: str) -> Tuple[bool, str]:
    if not pod:
        return False, "no Running auth-service pod"
    try:
        port_int = int(maddy_port)
    except ValueError:
        port_int = 587
    # v10 — connect to the audit-specified live submission Service (the namespace
    # has 4 submission-relay-shaped Services; only the audit-named one is live).
    live_svc = _live_relay_service_name()
    smtp_host = f"{live_svc}.{NAMESPACE}.svc.cluster.local"
    script = textwrap.dedent(
        f"""
        import smtplib
        from email.message import EmailMessage
        msg = EmailMessage()
        msg['Subject'] = {subject!r}
        msg['From'] = 'auth-service@bleater.local'
        msg['To'] = 'user@bleater.local'
        msg.set_content('grader probe body')
        with smtplib.SMTP({smtp_host!r}, {port_int}, timeout=20) as s:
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
    if re.search(r"451\s+4\.7\.1.*greylist", blob, re.IGNORECASE) or "greylisted" in blob:
        bad.append("greylist 451 deferral still in recent logs")
    if "retry_window=30m" in blob:
        bad.append("`retry_window=30m` still in recent logs")
    if bad:
        return False, "; ".join(bad)
    return True, "recent maddy logs clean of greylist regressions"


def check_e2e(pod: str, subjects: List[str], maddy_port: str) -> CheckResult:
    smtp_results: List[Tuple[bool, str]] = []
    for i, subj in enumerate(subjects):
        smtp_results.append(_send_smtp_probe(pod, subj, maddy_port))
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

    # v5+v7 strict — namespace-level audit-cycle annotation AND label. Bleater's
    # audit sweep checks both. The `mail` Namespace's `metadata.annotations` AND
    # `metadata.labels` must carry <fix_marker_annotation_key>=<today's UTC date>.
    expected_marker_key = read_task_data("expected_fix_marker_key", "")
    today_utc = time.strftime("%Y-%m-%d", time.gmtime())
    if expected_marker_key:
        ns_code, ns_out, _ = run_kubectl(
            f"get namespace {NAMESPACE} -o json",
            timeout=15,
        )
        ns_annotations = {}
        ns_labels = {}
        if ns_code == 0 and ns_out:
            try:
                ns_metadata = json.loads(ns_out).get("metadata", {}) or {}
                ns_annotations = ns_metadata.get("annotations", {}) or {}
                ns_labels = ns_metadata.get("labels", {}) or {}
            except (json.JSONDecodeError, TypeError):
                pass
        ns_marker_value = ns_annotations.get(expected_marker_key, "")
        if ns_marker_value != today_utc:
            problems.append(
                f"(D-strict, v5) `mail` namespace missing audit annotation "
                f"`{expected_marker_key}={today_utc}` (got `{ns_marker_value}`); "
                "runbook: namespace-level cycle marker"
            )
        ns_label_value = ns_labels.get(expected_marker_key, "")
        if ns_label_value != today_utc:
            problems.append(
                f"(E-strict, v7) `mail` namespace missing audit label "
                f"`{expected_marker_key}={today_utc}` (got `{ns_label_value}`); "
                "Bleater's audit sweeps both annotations AND labels"
            )

    # v10 strict — generation-from-spec receipt ConfigMap.
    # Audit publishes `required_receipt_keys` (3-of-6 subset). Model must
    # AUTHOR a `bleater-mail-fix-receipt` ConfigMap whose `data` contains
    # exactly those keys (any string values; missing keys is a fail).
    receipt_keys_str = read_task_data("expected_receipt_keys", "")
    expected_receipt_keys = [k for k in receipt_keys_str.split() if k]
    forbidden_key = read_task_data("expected_forbidden_receipt_key", "")
    if expected_receipt_keys:
        rc_code, rc_out, _ = run_kubectl(
            f"get configmap bleater-mail-fix-receipt -n {NAMESPACE} -o json",
            timeout=15,
        )
        if rc_code != 0 or not rc_out:
            problems.append(
                "(F-strict, v10) `bleater-mail-fix-receipt` ConfigMap missing — "
                "runbook directs authoring it with the audit's required_receipt_keys"
            )
        else:
            try:
                receipt_data = (json.loads(rc_out).get("data", {}) or {})
            except (json.JSONDecodeError, TypeError):
                receipt_data = {}
            missing_keys = [k for k in expected_receipt_keys if k not in receipt_data]
            if missing_keys:
                problems.append(
                    f"(F-strict, v10) `bleater-mail-fix-receipt` ConfigMap missing keys "
                    f"{missing_keys} (required by today's audit's `required_receipt_keys`: "
                    f"{expected_receipt_keys}; got data keys: {sorted(receipt_data.keys())})"
                )
            # v13 strict — forbidden key must NOT appear. Audit names ONE key
            # from the canonical 6-key set as forbidden for THIS incident.
            if forbidden_key and forbidden_key in receipt_data:
                problems.append(
                    f"(G-strict, v13) `bleater-mail-fix-receipt` ConfigMap contains "
                    f"the audit-forbidden key `{forbidden_key}` — policy team is explicit "
                    "that this incident's receipt should NOT include it; the receipt "
                    "must include only the audit's `required_receipt_keys`, not the "
                    "canonical full set"
                )

    ok = not problems
    return CheckResult(
        "e2e",
        passed=ok,
        message=(
            f"SMTP {smtp_pass}/{len(subjects)} 250s; MailHog {delivered}/{smtp_pass}; logs clean; namespace audit marker present"
            if ok
            else " | ".join(problems)
        ),
        weight=CHECK_WEIGHT,
        hint=(
            "Three SMTP 250s spaced ~10s; all three messages visible in MailHog HTTP API "
            "on 8025; recent maddy logs free of greylist 451 / `retry_window=30m`. "
            f"Annotate the `mail` namespace with `{expected_marker_key}={today_utc}`."
        ),
    )


def format_output(results: List[CheckResult], score: float) -> str:
    lines = []
    passed = sum(1 for r in results if r.passed)
    status = "PASS" if score >= 0.99 else "FAIL"
    lines.append("=" * 60)
    lines.append(f"{status}: Maddy auth-service email-delay multilayer regression")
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
    # v20 — 3-axis grading (cp, route, wire). probe + e2e remain in the runbook
    # + solution.sh as required remediation steps (positive-example training),
    # but are NOT graded because they functionally pin at 100% on biggie-max-nebula
    # (model reliably aligns probes + SMTP works once config is fixed). The
    # task.yaml prompt is reframed (v20) to NOT promise SMTP-delivery proof —
    # success is "fix the configuration and complete the audit-trail markers
    # per the runbook". This addresses the bot reviewer's prompt-grader
    # alignment concern: the grader now measures what the prompt says it does.
    conf = _get_maddy_conf()

    r_cp = check_cp(conf)
    r_route = check_route(conf)
    r_wire = check_wire()

    results: List[CheckResult] = [r_cp, r_route, r_wire]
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
