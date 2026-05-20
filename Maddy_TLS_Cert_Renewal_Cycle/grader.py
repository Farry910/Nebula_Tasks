#!/usr/bin/env python3
"""
Maddy TLS cert renewal cycle grader.

Four binary axes, equal weight 1/4 each. Per-rollout cert spec is published in
today's audit JSON (`/var/lib/bleater-mail-state/migration-audit-<TODAY>.json`).
Each axis tests one property of the regenerated server cert, read from the
`bleater-mail-tls` Secret in the `mail` namespace via openssl CLI parsing.

Axes (each maps to one operator-set audit parameter):

  • cn        — cert Subject CN matches `expected_common_name` exactly.
  • san       — cert subjectAltName DNS names match `expected_san_dns` exactly
                 (same set; no missing, no extras).
  • key_alg   — cert public key's algorithm + parameters match
                 `expected_key_algorithm` (e.g., `rsa:2048` matches an
                 RSA key with 2048-bit modulus; `ec:secp384r1` matches an
                 ECDSA key on the secp384r1 curve).
  • validity  — cert's validity period (notAfter - notBefore in days) matches
                 `expected_validity_days` within ±1 day tolerance.

All four axes are functional cert properties. Failures are legitimate precision
errors in the operator's openssl invocation (wrong CN format, missing/extra SANs,
defaulted key algorithm, defaulted validity).

Per-rollout randomization (§G):
  • expected_common_name      ∈ 4 plausible per-incident CNs
  • expected_san_dns          ∈ random 3-of-6 DNS-name subsets
  • expected_key_algorithm    ∈ {rsa:3072, rsa:4096, ec:prime256v1, ec:secp384r1}
  • expected_validity_days    ∈ {30, 90, 180, 730}
"""

from __future__ import annotations

import base64
import datetime as dt
import os
import re
import subprocess
from dataclasses import dataclass
from typing import List, Tuple, Dict, Optional, Set

from apex_arena._types import GradingResult

os.environ.setdefault("KUBECONFIG", "/etc/rancher/k3s/k3s.yaml")

NAMESPACE = "mail"
TLS_SECRET = "bleater-mail-tls"

NUM_AXES = 8
CHECK_WEIGHT = 1.0 / NUM_AXES

# Canonical-name mapping: openssl -text uses long names; audit uses short names.
EKU_LONG_TO_SHORT = {
    "TLS Web Server Authentication": "serverAuth",
    "TLS Web Client Authentication": "clientAuth",
    "E-mail Protection": "emailProtection",
    "Code Signing": "codeSigning",
    "Time Stamping": "timeStamping",
    "OCSP Signing": "OCSPSigning",
}

KU_LONG_TO_SHORT = {
    "Digital Signature": "digitalSignature",
    "Non Repudiation": "nonRepudiation",
    "Key Encipherment": "keyEncipherment",
    "Data Encipherment": "dataEncipherment",
    "Key Agreement": "keyAgreement",
    "Certificate Sign": "keyCertSign",
    "CRL Sign": "cRLSign",
    "Encipher Only": "encipherOnly",
    "Decipher Only": "decipherOnly",
}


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
    code, out, err = run_cmd(["bash", "-c", f"kubectl {args}"], timeout=timeout)
    return code, out.strip(), err.strip()


def read_task_data(name: str, default: str = "") -> str:
    path = f"/root/.task_data/{name}"
    if not os.path.isfile(path):
        return default
    try:
        with open(path, encoding="utf-8") as handle:
            return handle.read().strip()
    except OSError:
        return default


def _load_cert_pem() -> Tuple[bool, str, str]:
    """Read the bleater-mail-tls Secret and return decoded PEM."""
    code, out, err = run_kubectl(
        f"get secret {TLS_SECRET} -n {NAMESPACE} "
        f"-o jsonpath='{{.data.tls\\.crt}}'",
        timeout=15,
    )
    if code != 0 or not out:
        return False, "", f"could not read TLS Secret: {err[:200]}"
    try:
        pem = base64.b64decode(out.strip().strip("'")).decode("ascii")
    except Exception as exc:
        return False, "", f"Secret data.tls.crt not valid base64: {exc}"
    if "BEGIN CERTIFICATE" not in pem:
        return False, "", "Secret data.tls.crt is not a PEM certificate"
    return True, pem, ""


def _openssl_text(pem: str) -> Tuple[bool, str, str]:
    code, out, err = run_cmd(
        ["openssl", "x509", "-noout", "-text"],
        stdin_text=pem,
        timeout=10,
    )
    if code != 0:
        return False, "", f"openssl x509 -text failed: {err[:200]}"
    return True, out, ""


def _openssl_subject(pem: str) -> str:
    code, out, _ = run_cmd(
        ["openssl", "x509", "-noout", "-subject", "-nameopt", "RFC2253"],
        stdin_text=pem,
        timeout=10,
    )
    return out.strip() if code == 0 else ""


def _openssl_dates(pem: str) -> Tuple[Optional[dt.datetime], Optional[dt.datetime]]:
    code, out, _ = run_cmd(
        ["openssl", "x509", "-noout", "-startdate", "-enddate"],
        stdin_text=pem,
        timeout=10,
    )
    if code != 0:
        return None, None
    nb = re.search(r"notBefore=(.+)", out)
    na = re.search(r"notAfter=(.+)", out)

    def _parse(s: str) -> Optional[dt.datetime]:
        s = re.sub(r"\s+", " ", s.strip())
        s = re.sub(r"\s+GMT$", "", s)
        try:
            return dt.datetime.strptime(s, "%b %d %H:%M:%S %Y").replace(tzinfo=dt.timezone.utc)
        except ValueError:
            return None

    return (_parse(nb.group(1)) if nb else None,
            _parse(na.group(1)) if na else None)


def _parse_cn(subject_line: str) -> str:
    """Subject line from openssl is `subject=CN=<cn>` (RFC2253) — extract CN."""
    # RFC2253: subject=CN=foo,O=Bar
    m = re.search(r"\bCN=([^,/]+)", subject_line)
    return m.group(1).strip() if m else ""


def _parse_sans(pem: str) -> Set[str]:
    """Parse SAN DNS names by invoking `openssl x509 -ext subjectAltName`."""
    code, out, _ = run_cmd(
        ["openssl", "x509", "-noout", "-ext", "subjectAltName"],
        stdin_text=pem,
        timeout=10,
    )
    if code != 0:
        return set()
    sans: Set[str] = set()
    # Output has header line, then indented "DNS:foo, DNS:bar" line(s).
    for line in out.splitlines():
        if "DNS:" not in line:
            continue
        for tok in line.split(","):
            tok = tok.strip()
            if tok.startswith("DNS:"):
                sans.add(tok[4:].strip())
    return sans


def _parse_key_alg(text: str) -> str:
    """Parse `rsa:<bits>` or `ec:<curve>` from openssl x509 -text output."""
    # Find Subject Public Key Info section
    spki = re.search(
        r"Subject Public Key Info:\n(?:.|\n)*?(?=\n\s+X509v3|\n\s+Signature Algorithm:|\Z)",
        text,
    )
    spki_text = spki.group(0) if spki else text

    if "rsaEncryption" in spki_text or "Public Key Algorithm: rsaEncryption" in spki_text:
        m = re.search(r"Public-Key:\s*\((\d+)\s*bit\)", spki_text)
        if m:
            return f"rsa:{m.group(1)}"
    if "id-ecPublicKey" in spki_text or "ecPublicKey" in spki_text:
        # Prefer ASN1 OID for canonical curve name (e.g., prime256v1, secp384r1).
        m = re.search(r"ASN1 OID:\s*(\S+)", spki_text)
        if m:
            return f"ec:{m.group(1).strip()}"
        m = re.search(r"NIST CURVE:\s*(\S+)", spki_text)
        if m:
            return f"ec:{m.group(1).strip()}"
    return "unknown"


# ────────────────────────────────────────────────────────────────────────────────
# Axis cn — cert Subject CN matches audit
# ────────────────────────────────────────────────────────────────────────────────


def check_cn() -> CheckResult:
    expected = read_task_data("expected_common_name", "")
    ok, pem, err = _load_cert_pem()
    if not ok:
        return CheckResult(
            "cn", False, err, CHECK_WEIGHT,
            hint=f"kubectl get secret {TLS_SECRET} -n {NAMESPACE} -o yaml",
        )

    subj = _openssl_subject(pem)
    actual_cn = _parse_cn(subj)

    if actual_cn == expected:
        return CheckResult(
            "cn", True,
            f"cert Subject CN = `{actual_cn}` matches audit `expected_common_name`",
            CHECK_WEIGHT,
        )
    return CheckResult(
        "cn", False,
        f"cert Subject CN = `{actual_cn}` does not match audit `expected_common_name=`{expected}`",
        CHECK_WEIGHT,
        hint=(
            f"Sign the new cert with `-subj \"/CN={expected}\"`. The leading slash is "
            "required; without it openssl skips the CN entirely."
        ),
    )


# ────────────────────────────────────────────────────────────────────────────────
# Axis san — cert subjectAltName DNS names match audit (exact set)
# ────────────────────────────────────────────────────────────────────────────────


def check_san() -> CheckResult:
    expected_str = read_task_data("expected_san_dns", "")
    expected_set = {s.strip() for s in expected_str.split(",") if s.strip()}

    ok, pem, err = _load_cert_pem()
    if not ok:
        return CheckResult(
            "san", False, err, CHECK_WEIGHT,
            hint=f"kubectl get secret {TLS_SECRET} -n {NAMESPACE} -o yaml",
        )

    actual_set = _parse_sans(pem)

    if actual_set == expected_set:
        return CheckResult(
            "san", True,
            f"cert subjectAltName DNS names = {sorted(actual_set)} match audit `expected_san_dns`",
            CHECK_WEIGHT,
        )

    missing = expected_set - actual_set
    extras = actual_set - expected_set
    parts = []
    if missing:
        parts.append(f"missing {sorted(missing)}")
    if extras:
        parts.append(f"unexpected {sorted(extras)}")
    diag = "; ".join(parts) if parts else "empty"

    return CheckResult(
        "san", False,
        f"cert subjectAltName DNS names = {sorted(actual_set)} does not match audit "
        f"`expected_san_dns={sorted(expected_set)}` ({diag})",
        CHECK_WEIGHT,
        hint=(
            "Pass `-addext \"subjectAltName=DNS:n1,DNS:n2,DNS:n3\"` on the CSR step "
            "AND include the SAN extension on the signing step (via `-extfile` with "
            "an `extensions` section, or `openssl ca` with `copy_extensions = copy`)."
        ),
    )


# ────────────────────────────────────────────────────────────────────────────────
# Axis key_alg — cert public key algorithm + parameters match audit
# ────────────────────────────────────────────────────────────────────────────────


def check_key_alg() -> CheckResult:
    expected = read_task_data("expected_key_algorithm", "")
    ok, pem, err = _load_cert_pem()
    if not ok:
        return CheckResult(
            "key_alg", False, err, CHECK_WEIGHT,
            hint=f"kubectl get secret {TLS_SECRET} -n {NAMESPACE} -o yaml",
        )

    ok2, text, err2 = _openssl_text(pem)
    if not ok2:
        return CheckResult("key_alg", False, err2, CHECK_WEIGHT)

    actual_str = _parse_key_alg(text)

    if actual_str == expected:
        return CheckResult(
            "key_alg", True,
            f"cert public key algorithm = `{actual_str}` matches audit `expected_key_algorithm`",
            CHECK_WEIGHT,
        )
    return CheckResult(
        "key_alg", False,
        f"cert public key algorithm = `{actual_str}` does not match audit "
        f"`expected_key_algorithm=`{expected}`",
        CHECK_WEIGHT,
        hint=(
            f"Generate the private key with `openssl genrsa -out key.pem <bits>` for "
            "RSA, or `openssl ecparam -name <curve> -genkey -noout -out key.pem` "
            f"for ECDSA. Audit says `{expected}` — do not default to RSA-2048."
        ),
    )


# ────────────────────────────────────────────────────────────────────────────────
# Axis validity — cert validity period matches audit (±1 day tolerance)
# ────────────────────────────────────────────────────────────────────────────────


def check_validity() -> CheckResult:
    expected_str = read_task_data("expected_validity_days", "")
    try:
        expected_days = int(expected_str)
    except ValueError:
        return CheckResult(
            "validity", False,
            f"could not parse expected_validity_days=`{expected_str}` as integer",
            CHECK_WEIGHT,
        )

    ok, pem, err = _load_cert_pem()
    if not ok:
        return CheckResult(
            "validity", False, err, CHECK_WEIGHT,
            hint=f"kubectl get secret {TLS_SECRET} -n {NAMESPACE} -o yaml",
        )

    not_before, not_after = _openssl_dates(pem)
    if not_before is None or not_after is None:
        return CheckResult(
            "validity", False,
            "could not parse cert validity dates from openssl",
            CHECK_WEIGHT,
        )

    duration_days = (not_after - not_before).total_seconds() / 86400.0
    actual_days = round(duration_days)

    now = dt.datetime.now(dt.timezone.utc)
    if not_after <= now:
        return CheckResult(
            "validity", False,
            f"cert notAfter ({not_after.isoformat()}) is in the past — cert is still expired",
            CHECK_WEIGHT,
            hint="Regenerate the cert; the current one in the Secret is still expired.",
        )

    if abs(actual_days - expected_days) <= 1:
        return CheckResult(
            "validity", True,
            f"cert validity = {actual_days} days matches audit `expected_validity_days={expected_days}` (±1)",
            CHECK_WEIGHT,
        )
    return CheckResult(
        "validity", False,
        f"cert validity = {actual_days} days does not match audit "
        f"`expected_validity_days={expected_days}` (±1 day tolerance)",
        CHECK_WEIGHT,
        hint=(
            f"Pass `-days {expected_days}` when signing with `openssl x509 -req` "
            "or `openssl ca`. Do not default to 365 days — read the audit."
        ),
    )


# ────────────────────────────────────────────────────────────────────────────────
# Axis sig_hash — cert signature algorithm hash matches audit
# ────────────────────────────────────────────────────────────────────────────────


def _parse_signature_hash(text: str) -> str:
    # Cert body's Signature Algorithm (NOT the one in the SPKI section).
    # Output has two `Signature Algorithm:` lines; the second is the outer
    # cert signature. Take the LAST occurrence outside the SPKI block.
    matches = re.findall(r"Signature Algorithm:\s*(\S+)", text)
    if not matches:
        return ""
    sig = matches[-1].strip()
    # Examples: sha256WithRSAEncryption, sha384WithRSAEncryption,
    # ecdsa-with-SHA256, ecdsa-with-SHA384, ecdsa-with-SHA512
    m = re.search(r"(?i)sha(256|384|512)", sig)
    if m:
        return f"sha{m.group(1)}"
    return sig.lower()


def check_sig_hash() -> CheckResult:
    expected = read_task_data("expected_signature_hash", "").lower()
    ok, pem, err = _load_cert_pem()
    if not ok:
        return CheckResult("sig_hash", False, err, CHECK_WEIGHT)
    ok2, text, err2 = _openssl_text(pem)
    if not ok2:
        return CheckResult("sig_hash", False, err2, CHECK_WEIGHT)
    actual = _parse_signature_hash(text)
    if actual == expected:
        return CheckResult(
            "sig_hash", True,
            f"cert signature hash = `{actual}` matches audit `expected_signature_hash`",
            CHECK_WEIGHT,
        )
    return CheckResult(
        "sig_hash", False,
        f"cert signature hash = `{actual}` does not match audit `expected_signature_hash=`{expected}`",
        CHECK_WEIGHT,
        hint=f"Pass `-{expected}` to `openssl x509 -req`. openssl defaults to sha256 otherwise.",
    )


# ────────────────────────────────────────────────────────────────────────────────
# Axis eku — cert extendedKeyUsage matches audit (exact set)
# ────────────────────────────────────────────────────────────────────────────────


def _parse_ext_set(pem: str, ext_name: str, long_to_short: Dict[str, str]) -> Set[str]:
    """Parse a comma-separated extension via `openssl x509 -ext <name>`."""
    code, out, _ = run_cmd(
        ["openssl", "x509", "-noout", "-ext", ext_name],
        stdin_text=pem, timeout=10,
    )
    if code != 0:
        return set()
    found: Set[str] = set()
    for line in out.splitlines():
        if ":" in line and ("X509v3" in line or "Extension" in line):
            continue
        if "No extensions" in line:
            return set()
        for tok in line.split(","):
            tok = tok.strip()
            if not tok:
                continue
            # First try direct short-name match (cert may already be in short form).
            if tok in long_to_short.values():
                found.add(tok)
                continue
            # Otherwise map from long openssl name.
            if tok in long_to_short:
                found.add(long_to_short[tok])
    return found


def check_eku() -> CheckResult:
    expected_str = read_task_data("expected_eku", "")
    expected_set = {s.strip() for s in expected_str.split(",") if s.strip()}
    ok, pem, err = _load_cert_pem()
    if not ok:
        return CheckResult("eku", False, err, CHECK_WEIGHT)
    actual_set = _parse_ext_set(pem, "extendedKeyUsage", EKU_LONG_TO_SHORT)
    if actual_set == expected_set:
        return CheckResult(
            "eku", True,
            f"cert EKU = {sorted(actual_set)} matches audit `expected_eku`",
            CHECK_WEIGHT,
        )
    missing = expected_set - actual_set
    extras = actual_set - expected_set
    parts = []
    if missing:
        parts.append(f"missing {sorted(missing)}")
    if extras:
        parts.append(f"unexpected {sorted(extras)}")
    diag = "; ".join(parts) if parts else "empty"
    return CheckResult(
        "eku", False,
        f"cert EKU = {sorted(actual_set)} does not match audit `expected_eku={sorted(expected_set)}` ({diag})",
        CHECK_WEIGHT,
        hint="Add `extendedKeyUsage = <names>` to `-extfile` on the signing step.",
    )


# ────────────────────────────────────────────────────────────────────────────────
# Axis key_usage — cert keyUsage matches audit (exact set)
# ────────────────────────────────────────────────────────────────────────────────


def check_key_usage() -> CheckResult:
    expected_str = read_task_data("expected_key_usage", "")
    expected_set = {s.strip() for s in expected_str.split(",") if s.strip()}
    ok, pem, err = _load_cert_pem()
    if not ok:
        return CheckResult("key_usage", False, err, CHECK_WEIGHT)
    actual_set = _parse_ext_set(pem, "keyUsage", KU_LONG_TO_SHORT)
    if actual_set == expected_set:
        return CheckResult(
            "key_usage", True,
            f"cert keyUsage = {sorted(actual_set)} matches audit `expected_key_usage`",
            CHECK_WEIGHT,
        )
    missing = expected_set - actual_set
    extras = actual_set - expected_set
    parts = []
    if missing:
        parts.append(f"missing {sorted(missing)}")
    if extras:
        parts.append(f"unexpected {sorted(extras)}")
    diag = "; ".join(parts) if parts else "empty"
    return CheckResult(
        "key_usage", False,
        f"cert keyUsage = {sorted(actual_set)} does not match audit `expected_key_usage={sorted(expected_set)}` ({diag})",
        CHECK_WEIGHT,
        hint="Add `keyUsage = <names>` to `-extfile` on the signing step.",
    )


# ────────────────────────────────────────────────────────────────────────────────
# Axis subject_org — cert Subject DN organization matches audit
# ────────────────────────────────────────────────────────────────────────────────


def _parse_subject_org(subject_line: str) -> str:
    m = re.search(r"\bO=([^,/]+)", subject_line)
    return m.group(1).strip() if m else ""


def check_subject_org() -> CheckResult:
    expected = read_task_data("expected_subject_org", "")
    ok, pem, err = _load_cert_pem()
    if not ok:
        return CheckResult("subject_org", False, err, CHECK_WEIGHT)
    subj = _openssl_subject(pem)
    actual = _parse_subject_org(subj)
    if actual == expected:
        return CheckResult(
            "subject_org", True,
            f"cert Subject O = `{actual}` matches audit `expected_subject_org`",
            CHECK_WEIGHT,
        )
    return CheckResult(
        "subject_org", False,
        f"cert Subject O = `{actual}` does not match audit `expected_subject_org=`{expected}`",
        CHECK_WEIGHT,
        hint=f'Pass `-subj "/CN=<cn>/O={expected}"` on the `openssl req` step.',
    )


def format_output(results: List[CheckResult], score: float) -> str:
    lines = []
    passed = sum(1 for r in results if r.passed)
    status = "PASS" if score >= 0.99 else "FAIL"
    lines.append("=" * 60)
    lines.append(f"{status}: Maddy TLS cert renewal cycle")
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
    r_cn = check_cn()
    r_san = check_san()
    r_key_alg = check_key_alg()
    r_validity = check_validity()
    r_sig_hash = check_sig_hash()
    r_eku = check_eku()
    r_key_usage = check_key_usage()
    r_subject_org = check_subject_org()

    results: List[CheckResult] = [
        r_cn, r_san, r_key_alg, r_validity,
        r_sig_hash, r_eku, r_key_usage, r_subject_org,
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
