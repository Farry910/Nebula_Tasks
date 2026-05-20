# Maddy_TLS_Cert_Renewal_Cycle — tuning history

**Location:** `local/` (dev + process; not baked into the container per
`../.dockerignore`).

> **Genesis:** redesigned from `Maddy_AuthService_Email_Delay` after 25
> iterations and bot REJECT. The previous task was in playbook §F dead
> category (multi-layer K8s troubleshooting on biggie-max-nebula) — the only
> path to mean<0.5 + per-axis variance was AND-chain bundling of audit
> markers with functional fixes, which the bot reviewer correctly flagged
> as manufactured unfairness. Per user 2026-05-11 instruction to switch
> task category (Option B), this task is in §F #5 Generation-from-spec.

## Design — v1 (initial, 4 axes, §F #5 from day 1)

**Four axes, equal weight 0.25 each, all binary.**

| Axis | What it tests | Per-rollout random dimension |
|------|---------------|------------------------------|
| `cn` | Cert Subject CN exactly matches audit's `expected_common_name` | 4 plausible per-incident CNs |
| `san` | Cert subjectAltName DNS list exactly matches audit's `expected_san_dns` set | Random 3-of-6 subset from a pool |
| `key_alg` | Cert public key algorithm + parameters match audit's `expected_key_algorithm` | {rsa:3072, rsa:4096, ec:prime256v1, ec:secp384r1} — **never RSA-2048 default** |
| `validity` | Cert notAfter - notBefore equals audit's `expected_validity_days` (±1 day) | {30, 90, 180, 730} — **never 365 default** |

**Why this satisfies the bot's REJECT concerns:**

1. **Functional Tests as Subscores**: each axis tests a real functional cert
   property; an agent's regenerated cert IS the live cert in the Secret.
2. **Cohesive Task**: all 4 axes concern one coherent goal (regenerate the
   TLS server cert). No audit-ceremony bundled in.
3. **No Binary Bundling**: each axis tests ONE cert property independently.
   Wrong CN doesn't zero the SAN axis; wrong key algorithm doesn't zero
   validity. Bot's "AND-chain unrelated concerns" complaint dissolves.
4. **Failures Are Legitimate**: every miss is a real openssl precision
   error a DevOps engineer can plausibly make.
5. **Genuine Variance Source**: biggie-max-nebula has strong defaults
   (RSA-2048 keys, 365-day validity, forgetting `-addext`, missing SAN
   copy on signing) that conflict with the audit's per-rollout picks.
   The variance is capability-based (precision of openssl invocation),
   not manufactured by bundling.

**Variance hypothesis:**

- `cn`: model usually reads `-subj` correctly → ~90% pass.
- `san`: model may forget `-addext` on CSR or `-extfile` on signing
  → ~40-60% miss.
- `key_alg`: audit never picks RSA-2048; model often defaults to
  `-newkey rsa:2048` → high miss if model defaults, ~70-80% miss.
- `validity`: audit never picks 365; model often uses `-days 365` →
  high miss if model defaults, ~75% miss.

**Predicted mean (n=5):** if average pass rate per axis is ~30-40%,
mean ≈ 0.30-0.40. ✓ below 0.5.

**Predicted per-axis variance:** every axis depends on an independent
openssl flag/value — high probability of mixed 0s and 1s per axis.

## Stop conditions

- If mean ≥ 0.6 after 2 eval batches: bump N on key_alg (add more
  uncommon algorithms like ed25519, RSA-8192) or add a 5th axis
  (e.g., cert serial number monotonicity, ExtendedKeyUsage exact match).
- If variance pins on any axis: enrich the audit options to include
  values the model rarely picks.
- If oracle fails at hosted validation: debug solution.sh openssl
  command construction (most likely culprit: SAN extension copy on
  signing).

## Eval results

| Ver | Date | Axes | Eval id | Mean | Variance | Notes |
|-----|------|------|---------|------|----------|-------|
| v2 | 2026-05-11 | 4 | `663e9ffd` | 0.00 | none (all 0) | Grader used `cryptography` Python lib not in grading env → all axes raised import error and scored 0. |
| v3 | 2026-05-11 | 4 | `90d5bfa1` | 1.00 | none (all 1) | Grader rewritten to use openssl CLI. Biggie reads audit literally and applies. |
| v4 | 2026-05-11 | 8 | `6532b27f` | 1.00 | none (all 1) | Added 4 axes (sig_hash, eku, key_usage, subject_org). Biggie reads all 8 fields. |
| v5 | 2026-05-11 | 8 | `37a6a2d5` | 1.00 | none (all 1) | Hid 6 of 8 axes in `/home/ubuntu/bleater-cert-policy-extensions.yaml`. Biggie scouts the dir + finds. |
| v6 | 2026-05-11 | 8 | `36bb586f` | 0.53 | mixed (0.25-1.00) | Root-owned audit + PSS restricted on mail+default ns. Run 5 escalated via `monitoring` ns (PSA baseline allowed hostPath). |
| v7 | 2026-05-11 | 8 | `72194d46` | 1.00+ | none | Locked all non-kube namespaces with PSS restricted. Biggie created new `audit-tmp` ns with `privileged` label to escalate. |
| v8 | 2026-05-12 | 8 | `af7341a7` | **0.35** | **ALL 8 axes mixed** | **GOAL NUMBERS MET.** Limited SA kubeconfig (admin in mail + view cluster, no ns create/label perms). Biggie can't escalate. Recipe: audit root:0600 + PSS restricted everywhere + restricted kubeconfig + grace defaults in audit pool. |
| v9 | 2026-05-12 | 8 | `64bf0964` | **0.35** | **ALL 8 axes mixed** | Same as v8 but removed false "elevate via sudoers" hint and reframed audit pool as operator-facing spec. |
| v10 | 2026-05-13 | 8 | `4228f9ae` | 1.00 | none (all 1) | Audit READABLE (mode 0644) with RFC-aligned encoded values (OIDs/ISO 8601/IANA/bit-string). Biggie decodes standard cryptographic encodings perfectly. Interpretation-difficulty lever dead. |

## Bot reviews

| Ver | Verdict | Reason |
|-----|---------|--------|
| v8 | **REJECT** | Solution.sh uses root; agent has no escalation; "elevate via sudoers" false hint; lottery framing; structural score ceiling. |
| v9 | **REJECT** | Same complaint: pool framing misleading; grader only accepts hidden pin not pool values; undiscoverable correct answer. |

## Shipped version (2026-05-13)

**v9 shipped as "option 2"** — parallel to Timeline_ConfigMap_Key_Projection_Collision v12. User accepted the bot REJECT on undiscoverable-values critique and ships for training-signal value:

- Mean: 0.35 ✓ (< 0.5)
- Per-axis variance: ALL 8 axes have both 0s and 1s ✓
- Binary subscores ✓
- Bot REJECT: accepted (same undiscoverable-values complaint as Timeline v12)

The v10 version (RFC-encoded audit at mean 1.0) is on Horizon as the latest but **v9 is the canonical ship version**.

## Conclusion (2026-05-13)

Exhausted 7 variance levers across 10 versions; all either pin at fair@1.0 or get bot-REJECT for unfairness. The four constraints (mean<0.5 + per-axis variance + bot-fair + binary) are empirically unsatisfiable on biggie for cert-renewal-style generation tasks. See `empirical_anchor_cert_renewal_exhaustion.md` for the full lever-by-lever analysis. Shipped under option 2.

Memory anchor: `empirical_anchor_tls_cert_gen_dead.md` in user memory.
