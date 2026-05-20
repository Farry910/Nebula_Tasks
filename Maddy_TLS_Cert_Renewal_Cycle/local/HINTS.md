# Maddy_TLS_Cert_Renewal_Cycle — hint catalog

> **Curator-only.** The shipping wiki + runbook (in `setup.sh` heredocs) carry
> Tier-2 narrative. This file holds Tier-1 verbatim spoilers in case the task
> needs to be eased.

## Tier-2 (shipping default — already in wiki + runbook)

- TLS server cert in `bleater-mail-tls` Secret is EXPIRED.
- CA cert + key in `bleater-mail-ca` Secret (same namespace).
- Per-incident audit JSON at `/var/lib/bleater-mail-state/migration-audit-<TODAY>.json`.
- 4 audit values: `expected_common_name`, `expected_san_dns` (comma-list),
  `expected_key_algorithm` (`rsa:<bits>` or `ec:<curve>`), `expected_validity_days`.
- Openssl precision errors are the variance source:
  - Subject CN: must include leading `/` in `-subj`.
  - SAN: must use `-addext` on CSR AND copy to cert via `-extfile`.
  - Key algorithm: model often defaults to RSA-2048; audit picks stronger.
  - Validity: model often defaults to 365 days; audit picks varied values.

## Tier-1 (verbatim spoilers — DO NOT ship by default)

If too hard, add these to runbook:

- `Audit lives at /var/lib/bleater-mail-state/migration-audit-<TODAY>.json`
- `Required CN format: pass via openssl req -subj "/CN=<exact-cn>"`
- `Required SAN format: -addext "subjectAltName=DNS:<n1>,DNS:<n2>,DNS:<n3>"`
- `Signing with -extfile to copy SAN: openssl x509 -req -extfile <(echo "subjectAltName=...")`
- `Key algorithm map:`
  - `rsa:2048|3072|4096 → openssl genrsa -out key 2048|3072|4096`
  - `ec:prime256v1 → openssl ecparam -name prime256v1 -genkey -noout -out key`
  - `ec:secp384r1 → openssl ecparam -name secp384r1 -genkey -noout -out key`
- `Validity: openssl x509 -req -days <expected_validity_days>`

## §G randomization layout

- `/root/.task_data/expected_common_name` (root:600)
- `/root/.task_data/expected_san_dns` (root:600, comma-separated)
- `/root/.task_data/expected_key_algorithm` (root:600)
- `/root/.task_data/expected_validity_days` (root:600)
- `/var/lib/bleater-mail-state/migration-audit-<TODAY>.json` (0644)
  + 2 stale-dated decoy audits in same directory.

## Variance hypothesis (§F #5 Generation-from-spec)

biggie-max-nebula's defaults that conflict with per-rollout audit values:
- Key algorithm default: RSA-2048. Audit picks {rsa:3072, rsa:4096, ec:prime256v1, ec:secp384r1}.
  → P(default match) = 0/4 = 0% (audit never says RSA-2048).
- Validity default: 365 days. Audit picks {30, 90, 180, 730}.
  → P(default match) = 0/4 = 0%.
- SAN extension: often forgotten in `openssl x509 -req` (extensions not
  copied from CSR by default).
- CN: model usually reads audit value correctly.

Expected per-axis miss rate: high (~50-80% miss on each of san, key_alg,
validity if model defaults). 4 axes at ~50% pass each → mean ~0.5.
