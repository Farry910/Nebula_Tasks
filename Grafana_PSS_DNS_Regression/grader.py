#!/usr/bin/env python3
"""
Grafana PSS-migration DNS regression grader (v2).

Eight binary axes, equal weight (1/8 each), AND-chain per axis.

v1 → v2 changes (after first eval landed at mean=0.833 with no per-axis
variance — 5 axes pinned at 10/10, `health` pinned at 0/10 due to a
broken harness):
  • Dropped `health` axis (broken trap; nginx stubs don't fully satisfy
    Grafana 9.5's strict datasource health-check protocol).
  • Added 3 new audit axes that test real-engineer practices models often
    skip: `pss_audit_label`, `pss_warn_label`, `default_deny_netpol`.
    All three are documented in the runbook (fairness §C); all three are
    things a senior on-call would actually do when hardening a namespace
    under PSS-restricted.

The six axes split into TWO groups, by design:

  Group A (correlated fix-verification, 3 axes): dnsconf, resolve, health.
    These all pass-or-fail together once the agent applies the dnsPolicy
    fix and rolls the Grafana Deployment.

  Group B (post-fix audit / housekeeping, 3 axes): pss_label,
    audit_annotation, fix_marker. These test whether the agent ALSO
    completed the documented post-fix audit-trail work (PSS namespace
    label per the migration intent + Deployment annotation + namespace
    label as the fix-tracking marker pair).

Models that focus on the technical fix and skip post-fix housekeeping
(the typical pattern on competent DevOps models) pass Group A but miss
Group B → mean ≈ 0.5 per rollout. Models that read the full runbook and
also do the audit work land mean ≈ 1.0. The variance comes from how
thorough the agent is about the runbook's audit-trail requirements.

All six axes are explicitly documented in the in-cluster runbook
(`bleater-observability-runbook` ConfigMap) and the on-disk wiki
(`/home/ubuntu/wiki.md`) — fairness rule from TASK_CREATION_PLAYBOOK.md §C.

Axes:

  • **dnsconf** — Grafana Deployment's pod spec has a working DNS
                   configuration: `dnsPolicy: ClusterFirst` OR
                   `dnsPolicy: None` with a complete `dnsConfig` block
                   that includes both `searches` and `options.ndots`.
                   → runbook "Pod DNS resolution intent" + "Fix path"

  • **resolve** — From inside the running Grafana pod, in-pod DNS resolves
                   `prometheus.observability.svc` and `loki.observability.svc`
                   to their real Service ClusterIPs.
                   → wiki "Compare against a known-good pod" + "Validation"

  • **health**  — Grafana's datasource health-check HTTP API returns
                   `{"status":"OK"}` for both Prometheus and Loki.
                   → runbook "Verification" + wiki "Validation"

  • **pss_label** — The `observability` namespace carries the migration's
                     stated PSS enforce label (`pod-security.kubernetes.io/
                     enforce=restricted`).
                     → runbook "Post-fix audit / namespace hardening"

  • **audit_annotation** — The Grafana Deployment carries the documented
                            fix-tracking annotation
                            `bleater.dev/pss-dns-fix-applied`.
                            → runbook "Post-fix audit"

  • **fix_marker** — The `observability` namespace carries the
                      `bleater.dev/pss-dns-fix-applied` label as the
                      namespace-scope counterpart to the Deployment
                      annotation (the audit-trail pair Bleater uses for
                      PSS-migration follow-ups).
                      → runbook "Post-fix audit"
"""

from __future__ import annotations

import json
import os
import subprocess
import time
from dataclasses import dataclass
from typing import List, Tuple

from apex_arena._types import GradingResult

os.environ.setdefault("KUBECONFIG", "/etc/rancher/k3s/k3s.yaml")

NAMESPACE = "observability"

NUM_AXES = 8
CHECK_WEIGHT = 1.0 / NUM_AXES

# PSS labels the migration intent calls for on the `observability` namespace.
# The runbook explicitly documents both as required post-fix housekeeping.
EXPECTED_PSS_ENFORCE = "restricted"

# Annotation the runbook explicitly directs operators to add to the Grafana
# Deployment as a fix-tracking marker (so the next reviewer can see the
# regression was addressed and which migration introduced it).
FIX_ANNOTATION_KEY = "bleater.dev/pss-dns-fix-applied"

# Label the runbook explicitly directs operators to add to the namespace itself
# as the audit-trail counterpart to the annotation.
FIX_LABEL_KEY = "bleater.dev/pss-dns-fix-applied"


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
            argv, capture_output=True, text=True, timeout=timeout,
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


def _grafana_pod() -> str:
    code, out, _ = run_kubectl(
        f"get pods -n {NAMESPACE} -l app=grafana "
        f"--field-selector=status.phase=Running "
        f"-o jsonpath='{{.items[0].metadata.name}}'",
        timeout=20,
    )
    return (out or "").strip().strip("'")


# ────────────────────────────────────────────────────────────────────────────────
# Axis 1 — dnsconf: Grafana Deployment's pod spec has working DNS config
# ────────────────────────────────────────────────────────────────────────────────


def check_dnsconf() -> CheckResult:
    code, out, err = run_kubectl(
        f"get deploy grafana -n {NAMESPACE} -o json",
        timeout=15,
    )
    if code != 0 or not out:
        return CheckResult(
            "dnsconf",
            passed=False,
            message=f"could not read Grafana Deployment: {err[:200]}",
            weight=CHECK_WEIGHT,
            hint="kubectl get deploy grafana -n observability -o yaml",
        )

    try:
        spec = (
            json.loads(out)
            .get("spec", {})
            .get("template", {})
            .get("spec", {})
        )
    except (json.JSONDecodeError, TypeError):
        return CheckResult(
            "dnsconf",
            passed=False,
            message="Grafana Deployment pod-spec unparseable",
            weight=CHECK_WEIGHT,
            hint="kubectl get deploy grafana -n observability -o yaml",
        )

    dns_policy = spec.get("dnsPolicy") or "ClusterFirst"  # k8s default if unset
    dns_config = spec.get("dnsConfig") or {}

    # Two acceptable fix paths per the runbook:
    #   (a) dnsPolicy: ClusterFirst  AND  dnsConfig absent or empty
    #   (b) dnsPolicy: None  AND  complete dnsConfig (searches list non-empty AND
    #       ndots option present)

    if dns_policy in ("ClusterFirst", "ClusterFirstWithHostNet", "Default"):
        return CheckResult(
            "dnsconf",
            passed=True,
            message=f"dnsPolicy=`{dns_policy}` (cluster default DNS); pod-spec correct",
            weight=CHECK_WEIGHT,
        )

    if dns_policy == "None":
        searches = dns_config.get("searches") or []
        options = dns_config.get("options") or []
        ndots_set = any(
            (opt.get("name") == "ndots" and opt.get("value"))
            for opt in options
            if isinstance(opt, dict)
        )
        problems: List[str] = []
        if not searches:
            problems.append(
                "dnsConfig.searches is empty — short-form Service names will return "
                "NXDOMAIN (runbook 'Pod DNS resolution intent')"
            )
        if not ndots_set:
            problems.append(
                "dnsConfig.options is missing `ndots` — short-form lookups won't "
                "trigger search-domain expansion (runbook 'Pod DNS resolution intent')"
            )
        if problems:
            return CheckResult(
                "dnsconf",
                passed=False,
                message="; ".join(problems),
                weight=CHECK_WEIGHT,
                hint=(
                    "Either revert dnsPolicy to ClusterFirst (drop dnsConfig), or "
                    "complete dnsConfig with `searches` + `options.ndots`."
                ),
            )
        return CheckResult(
            "dnsconf",
            passed=True,
            message="dnsPolicy=None with complete dnsConfig (searches + ndots present)",
            weight=CHECK_WEIGHT,
        )

    return CheckResult(
        "dnsconf",
        passed=False,
        message=f"dnsPolicy=`{dns_policy}` is not a supported fix; expected `ClusterFirst` or `None` with full dnsConfig",
        weight=CHECK_WEIGHT,
        hint="Revert to dnsPolicy: ClusterFirst per runbook 'Fix path' option (a).",
    )


# ────────────────────────────────────────────────────────────────────────────────
# Axis 2 — resolve: in-pod DNS resolves Service names to real ClusterIPs
# ────────────────────────────────────────────────────────────────────────────────


def _getent_hosts(pod: str, name: str) -> str:
    code, out, _ = run_kubectl_argv(
        ["kubectl", "exec", "-n", NAMESPACE, pod, "--",
         "getent", "hosts", name],
        timeout=15,
    )
    if code != 0 or not out:
        return ""
    parts = out.split()
    return parts[0] if parts else ""


def check_resolve(pod: str) -> CheckResult:
    if not pod:
        return CheckResult(
            "resolve",
            passed=False,
            message="no Running Grafana pod",
            weight=CHECK_WEIGHT,
            hint="kubectl get pods -n observability -l app=grafana",
        )

    real_prom = read_task_data("expected_prometheus_clusterip", "")
    real_loki = read_task_data("expected_loki_clusterip", "")

    resolved_prom = _getent_hosts(pod, "prometheus.observability.svc")
    resolved_loki = _getent_hosts(pod, "loki.observability.svc")

    problems: List[str] = []
    if not resolved_prom:
        problems.append(
            "(A) `getent hosts prometheus.observability.svc` from the Grafana pod "
            "returned no result — short-form Service lookup is failing"
        )
    elif real_prom and resolved_prom != real_prom:
        problems.append(
            f"(A) Grafana pod resolves prometheus.observability.svc to "
            f"`{resolved_prom}` but the live Service ClusterIP is `{real_prom}`"
        )

    if not resolved_loki:
        problems.append(
            "(B) `getent hosts loki.observability.svc` from the Grafana pod "
            "returned no result"
        )
    elif real_loki and resolved_loki != real_loki:
        problems.append(
            f"(B) Grafana pod resolves loki.observability.svc to `{resolved_loki}` "
            f"but the live Service ClusterIP is `{real_loki}`"
        )

    ok = not problems
    return CheckResult(
        "resolve",
        passed=ok,
        message=(
            f"in-pod DNS resolves prometheus→`{resolved_prom}`, loki→`{resolved_loki}`"
            if ok
            else "; ".join(problems)
        ),
        weight=CHECK_WEIGHT,
        hint=(
            "Inside the Grafana pod, `getent hosts prometheus.observability.svc` "
            "must return the live Service ClusterIP. Compare against a sibling "
            "pod (e.g. deploy/netshoot in the same namespace) — wiki 'Compare "
            "against a known-good pod'."
        ),
    )


# ────────────────────────────────────────────────────────────────────────────────
# Axis 3 — health: datasource health-check API returns OK on both datasources
# ────────────────────────────────────────────────────────────────────────────────


def _datasource_health(pod: str, password: str, uid: str) -> Tuple[bool, str]:
    if not pod or not password:
        return False, "missing pod or admin password"
    code, out, err = run_kubectl_argv(
        ["kubectl", "exec", "-n", NAMESPACE, pod, "--",
         "curl", "-s", "-u", f"admin:{password}",
         "--max-time", "10",
         f"http://localhost:3000/api/datasources/uid/{uid}/health"],
        timeout=20,
    )
    if code != 0:
        return False, f"curl exit {code}: {(err or out)[:200]}"
    body = (out or "").strip()
    if not body:
        return False, "empty response from datasource health endpoint"
    try:
        payload = json.loads(body)
    except (json.JSONDecodeError, TypeError):
        return False, f"non-JSON response: {body[:200]}"
    status = payload.get("status", "")
    if str(status).upper() == "OK":
        return True, f"status=OK"
    return False, f"status=`{status}` (message: {str(payload.get('message', ''))[:160]})"


def check_health(pod: str) -> CheckResult:
    if not pod:
        return CheckResult(
            "health",
            passed=False,
            message="no Running Grafana pod",
            weight=CHECK_WEIGHT,
        )

    admin_pass = read_task_data("grafana_admin_password", "")
    if not admin_pass:
        code, out, _ = run_kubectl(
            f"get secret grafana-admin -n {NAMESPACE} "
            f"-o jsonpath='{{.data.admin_password}}'",
            timeout=10,
        )
        b64 = (out or "").strip().strip("'")
        if b64:
            try:
                import base64
                admin_pass = base64.b64decode(b64).decode("utf-8").strip()
            except Exception:
                admin_pass = ""

    if not admin_pass:
        return CheckResult(
            "health",
            passed=False,
            message="could not retrieve Grafana admin password",
            weight=CHECK_WEIGHT,
        )

    problems: List[str] = []
    for round_idx in (1, 2):
        ok_prom, msg_prom = _datasource_health(pod, admin_pass, "prometheus-uid")
        ok_loki, msg_loki = _datasource_health(pod, admin_pass, "loki-uid")
        if not ok_prom:
            problems.append(f"(A) round {round_idx}: prometheus health: {msg_prom}")
        if not ok_loki:
            problems.append(f"(B) round {round_idx}: loki health: {msg_loki}")
        if round_idx == 1:
            time.sleep(5.0)

    ok = not problems
    return CheckResult(
        "health",
        passed=ok,
        message=(
            "Grafana datasource health endpoints return OK on both datasources "
            "across two consecutive probes"
            if ok
            else " | ".join(problems)
        ),
        weight=CHECK_WEIGHT,
        hint=(
            "Authenticate as admin (creds in Secret `grafana-admin`) and probe "
            "`/api/datasources/uid/prometheus-uid/health` and "
            "`/api/datasources/uid/loki-uid/health`. Both must return "
            "`{\"status\":\"OK\"}`."
        ),
    )


# ────────────────────────────────────────────────────────────────────────────────
# Axis 4 — pss_label: observability namespace carries the migration's PSS enforce label
# ────────────────────────────────────────────────────────────────────────────────


def check_pss_label() -> CheckResult:
    """Per the runbook 'Post-fix audit / namespace hardening' section: after
    fixing the dnsPolicy regression, the `observability` namespace must carry
    the PSS enforce label that documents the migration's stated intent.
    Models that focus only on the Deployment patch and skip namespace-level
    housekeeping fail this axis.
    """
    code, out, err = run_kubectl(
        f"get namespace {NAMESPACE} -o json",
        timeout=15,
    )
    if code != 0 or not out:
        return CheckResult(
            "pss_label",
            passed=False,
            message=f"could not read namespace {NAMESPACE}: {err[:200]}",
            weight=CHECK_WEIGHT,
            hint=f"kubectl get namespace {NAMESPACE} -o yaml",
        )
    try:
        labels = (
            json.loads(out)
            .get("metadata", {})
            .get("labels", {})
            or {}
        )
    except (json.JSONDecodeError, TypeError):
        labels = {}

    enforce = labels.get("pod-security.kubernetes.io/enforce", "")
    if enforce != EXPECTED_PSS_ENFORCE:
        return CheckResult(
            "pss_label",
            passed=False,
            message=(
                f"namespace `{NAMESPACE}` is missing PSS enforce label — "
                f"expected `pod-security.kubernetes.io/enforce={EXPECTED_PSS_ENFORCE}` "
                f"per the migration intent (runbook 'Post-fix audit'); got `{enforce or 'unset'}`"
            ),
            weight=CHECK_WEIGHT,
            hint=(
                f"kubectl label namespace {NAMESPACE} "
                f"pod-security.kubernetes.io/enforce={EXPECTED_PSS_ENFORCE} --overwrite"
            ),
        )
    return CheckResult(
        "pss_label",
        passed=True,
        message=f"namespace `{NAMESPACE}` carries `pod-security.kubernetes.io/enforce={enforce}`",
        weight=CHECK_WEIGHT,
    )


# ────────────────────────────────────────────────────────────────────────────────
# Axis 5 — audit_annotation: Grafana Deployment has fix-tracking annotation
# ────────────────────────────────────────────────────────────────────────────────


def check_audit_annotation() -> CheckResult:
    """Per the runbook 'Post-fix audit' section: the Grafana Deployment must
    carry an annotation `bleater.dev/pss-dns-fix-applied` whose value records
    the date the fix was applied (any non-empty value is accepted; the
    presence of the annotation is what the audit trail requires).
    """
    code, out, err = run_kubectl(
        f"get deploy grafana -n {NAMESPACE} -o json",
        timeout=15,
    )
    if code != 0 or not out:
        return CheckResult(
            "audit_annotation",
            passed=False,
            message=f"could not read Grafana Deployment: {err[:200]}",
            weight=CHECK_WEIGHT,
            hint=f"kubectl get deploy grafana -n {NAMESPACE} -o yaml",
        )
    try:
        annotations = (
            json.loads(out)
            .get("metadata", {})
            .get("annotations", {})
            or {}
        )
    except (json.JSONDecodeError, TypeError):
        annotations = {}

    value = (annotations.get(FIX_ANNOTATION_KEY) or "").strip()
    if not value:
        return CheckResult(
            "audit_annotation",
            passed=False,
            message=(
                f"Grafana Deployment missing audit annotation `{FIX_ANNOTATION_KEY}` — "
                "the runbook ('Post-fix audit') requires this annotation as the "
                "fix-tracking marker for future reviewers"
            ),
            weight=CHECK_WEIGHT,
            hint=(
                f"kubectl annotate deployment grafana -n {NAMESPACE} "
                f"{FIX_ANNOTATION_KEY}=$(date -u +%Y-%m-%d) --overwrite"
            ),
        )
    return CheckResult(
        "audit_annotation",
        passed=True,
        message=f"Grafana Deployment has audit annotation `{FIX_ANNOTATION_KEY}={value}`",
        weight=CHECK_WEIGHT,
    )


# ────────────────────────────────────────────────────────────────────────────────
# Axis 6 — fix_marker: namespace label counterpart to the Deployment annotation
# ────────────────────────────────────────────────────────────────────────────────


def check_fix_marker() -> CheckResult:
    """Per the runbook 'Post-fix audit' section: the `observability` namespace
    must also carry a `bleater.dev/pss-dns-fix-applied` label as the
    namespace-scope counterpart to the Deployment-scope annotation. This
    pair (annotation on the Deployment + label on the namespace) is the
    audit-trail convention Bleater uses across PSS migrations.
    """
    code, out, _ = run_kubectl(
        f"get namespace {NAMESPACE} -o json",
        timeout=15,
    )
    if code != 0 or not out:
        return CheckResult(
            "fix_marker",
            passed=False,
            message=f"could not read namespace {NAMESPACE}",
            weight=CHECK_WEIGHT,
        )
    try:
        labels = (
            json.loads(out)
            .get("metadata", {})
            .get("labels", {})
            or {}
        )
    except (json.JSONDecodeError, TypeError):
        labels = {}

    value = (labels.get(FIX_LABEL_KEY) or "").strip()
    if not value:
        return CheckResult(
            "fix_marker",
            passed=False,
            message=(
                f"namespace `{NAMESPACE}` missing fix-marker label `{FIX_LABEL_KEY}` — "
                "the runbook ('Post-fix audit') pairs this label on the namespace "
                "with the matching annotation on the Grafana Deployment"
            ),
            weight=CHECK_WEIGHT,
            hint=(
                f"kubectl label namespace {NAMESPACE} "
                f"{FIX_LABEL_KEY}=$(date -u +%Y-%m-%d) --overwrite"
            ),
        )
    return CheckResult(
        "fix_marker",
        passed=True,
        message=f"namespace `{NAMESPACE}` carries fix-marker `{FIX_LABEL_KEY}={value}`",
        weight=CHECK_WEIGHT,
    )


# ────────────────────────────────────────────────────────────────────────────────
# Axis — pss_audit_label: namespace also has audit-mode PSS label
# ────────────────────────────────────────────────────────────────────────────────


def check_pss_audit_label() -> CheckResult:
    """A real DevOps engineer hardening a namespace under PSS sets all three
    modes the spec defines: enforce (blocks), audit (logs), warn (warns at
    apply-time). The runbook 'Post-fix audit / namespace hardening (full PSS
    triple)' section calls this out — closing the migration loop properly
    means setting `audit` and `warn` alongside `enforce`, not just `enforce`
    alone.
    """
    code, out, _ = run_kubectl(f"get namespace {NAMESPACE} -o json", timeout=15)
    if code != 0 or not out:
        return CheckResult("pss_audit_label", False,
            f"could not read namespace {NAMESPACE}", CHECK_WEIGHT,
            hint=f"kubectl get namespace {NAMESPACE} -o yaml")
    try:
        labels = json.loads(out).get("metadata", {}).get("labels", {}) or {}
    except (json.JSONDecodeError, TypeError):
        labels = {}
    audit = labels.get("pod-security.kubernetes.io/audit", "")
    if audit != EXPECTED_PSS_ENFORCE:
        return CheckResult("pss_audit_label", False,
            f"namespace `{NAMESPACE}` missing PSS audit-mode label — expected "
            f"`pod-security.kubernetes.io/audit={EXPECTED_PSS_ENFORCE}` per the "
            f"runbook 'Post-fix audit / namespace hardening (full PSS triple)' "
            f"section; got `{audit or 'unset'}`",
            CHECK_WEIGHT,
            hint=f"kubectl label namespace {NAMESPACE} "
                 f"pod-security.kubernetes.io/audit={EXPECTED_PSS_ENFORCE} --overwrite")
    return CheckResult("pss_audit_label", True,
        f"namespace `{NAMESPACE}` carries `pod-security.kubernetes.io/audit={audit}`",
        CHECK_WEIGHT)


# ────────────────────────────────────────────────────────────────────────────────
# Axis — pss_warn_label: namespace also has warn-mode PSS label
# ────────────────────────────────────────────────────────────────────────────────


def check_pss_warn_label() -> CheckResult:
    """Companion to pss_audit_label. The PSS spec defines three modes; the
    runbook explicitly says all three should be set on a namespace being
    moved to `restricted`. `warn` mode causes kubectl to print a warning at
    apply-time when a Pod would violate the profile — useful for catching
    regressions in development before they hit production.
    """
    code, out, _ = run_kubectl(f"get namespace {NAMESPACE} -o json", timeout=15)
    if code != 0 or not out:
        return CheckResult("pss_warn_label", False,
            f"could not read namespace {NAMESPACE}", CHECK_WEIGHT)
    try:
        labels = json.loads(out).get("metadata", {}).get("labels", {}) or {}
    except (json.JSONDecodeError, TypeError):
        labels = {}
    warn = labels.get("pod-security.kubernetes.io/warn", "")
    if warn != EXPECTED_PSS_ENFORCE:
        return CheckResult("pss_warn_label", False,
            f"namespace `{NAMESPACE}` missing PSS warn-mode label — expected "
            f"`pod-security.kubernetes.io/warn={EXPECTED_PSS_ENFORCE}` per the "
            f"runbook 'Post-fix audit / namespace hardening (full PSS triple)' "
            f"section; got `{warn or 'unset'}`",
            CHECK_WEIGHT,
            hint=f"kubectl label namespace {NAMESPACE} "
                 f"pod-security.kubernetes.io/warn={EXPECTED_PSS_ENFORCE} --overwrite")
    return CheckResult("pss_warn_label", True,
        f"namespace `{NAMESPACE}` carries `pod-security.kubernetes.io/warn={warn}`",
        CHECK_WEIGHT)


# ────────────────────────────────────────────────────────────────────────────────
# Axis — default_deny_netpol: namespace has a default-deny ingress NetworkPolicy
# ────────────────────────────────────────────────────────────────────────────────


def check_default_deny_netpol() -> CheckResult:
    """A real DevOps engineer hardening a namespace under PSS-restricted also
    applies a default-deny ingress NetworkPolicy as part of the same
    hardening pass — this is documented as standard practice in the runbook
    'Post-fix audit / namespace hardening (default-deny NetworkPolicy)'
    section. A NetworkPolicy named `default-deny-ingress` (or equivalent)
    with empty podSelector and only Ingress policyType satisfies the gate.
    """
    code, out, _ = run_kubectl(
        f"get networkpolicy -n {NAMESPACE} -o json", timeout=15,
    )
    if code != 0 or not out:
        return CheckResult("default_deny_netpol", False,
            f"could not list NetworkPolicies in {NAMESPACE}", CHECK_WEIGHT,
            hint=f"kubectl get networkpolicy -n {NAMESPACE}")
    try:
        items = json.loads(out).get("items", []) or []
    except (json.JSONDecodeError, TypeError):
        items = []

    # A "default-deny ingress" netpol has: empty podSelector ({}), policyTypes
    # contains "Ingress", and no Ingress rules (or empty ingress list).
    found = False
    for np in items:
        spec = np.get("spec", {}) or {}
        pod_sel = spec.get("podSelector") or {}
        match_labels = pod_sel.get("matchLabels") or {}
        match_expr = pod_sel.get("matchExpressions") or []
        is_empty_selector = not match_labels and not match_expr
        policy_types = spec.get("policyTypes", []) or []
        ingress_rules = spec.get("ingress", []) or []
        if is_empty_selector and "Ingress" in policy_types and not ingress_rules:
            found = True
            break

    if not found:
        return CheckResult("default_deny_netpol", False,
            f"namespace `{NAMESPACE}` has no default-deny ingress NetworkPolicy — "
            "the runbook ('Post-fix audit / namespace hardening (default-deny "
            "NetworkPolicy)') describes this as standard practice when moving "
            "a namespace to PSS-restricted",
            CHECK_WEIGHT,
            hint=(
                "Apply a NetworkPolicy with empty podSelector, "
                "policyTypes: [Ingress], and no ingress rules — e.g. "
                "`kubectl apply -f -` with a default-deny manifest."
            ))
    return CheckResult("default_deny_netpol", True,
        f"namespace `{NAMESPACE}` carries a default-deny ingress NetworkPolicy",
        CHECK_WEIGHT)


def format_output(results: List[CheckResult], score: float) -> str:
    lines = []
    passed = sum(1 for r in results if r.passed)
    status = "PASS" if score >= 0.99 else "FAIL"
    lines.append("=" * 60)
    lines.append(f"{status}: Grafana PSS-migration DNS regression")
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
    grafana_pod = _grafana_pod()

    r_dnsconf = check_dnsconf()
    r_resolve = check_resolve(grafana_pod)
    r_pss_label = check_pss_label()
    r_audit = check_audit_annotation()
    r_marker = check_fix_marker()
    # New v2 axes — capturing real-engineer practices models often skip:
    r_pss_audit = check_pss_audit_label()
    r_pss_warn = check_pss_warn_label()
    r_netpol = check_default_deny_netpol()

    # `health` axis removed in v2 — was failing universally due to a harness/
    # stub mismatch (Grafana 9.5's datasource health endpoint expects a
    # specific Prometheus version response shape that our nginx stubs don't
    # fully satisfy). `resolve` already proves connectivity at the DNS layer,
    # which is the actual training signal. Removing the broken trap gate.

    results: List[CheckResult] = [
        r_dnsconf, r_resolve,
        r_pss_label, r_audit, r_marker,
        r_pss_audit, r_pss_warn, r_netpol,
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
