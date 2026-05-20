#!/bin/bash
set -e

# Maddy_TLS_Cert_Renewal_Cycle — oracle solution.
# Regenerate the relay's TLS server cert per today's per-incident audit:
#   • expected_common_name      → cert Subject CN
#   • expected_san_dns          → cert subjectAltName extension
#   • expected_key_algorithm    → private key algorithm + parameters
#   • expected_validity_days    → cert validity period

WORK=
cleanup() { [ -n "$WORK" ] && rm -rf "$WORK" 2>/dev/null; }
trap cleanup EXIT

K3S_KC=/etc/rancher/k3s/k3s.yaml
unset KUBECONFIG
if [ -r /home/ubuntu/.kube/config ]; then
    export KUBECONFIG=/home/ubuntu/.kube/config
elif [ -r "$K3S_KC" ]; then
    export KUBECONFIG=$K3S_KC
else
    echo "Error: no readable kubeconfig" >&2
    exit 1
fi

echo "=== Maddy TLS server cert renewal cycle ==="

# ─── Read today's per-incident audit ────────────────────────────────
STATE_DIR=/var/lib/bleater-mail-state
TODAY=$(date -u +%Y-%m-%d)
SNAPSHOT="${STATE_DIR}/migration-audit-${TODAY}.json"
if [ ! -r "$SNAPSHOT" ]; then
    SNAPSHOT=$(ls -1 "${STATE_DIR}"/migration-audit-*.json 2>/dev/null | sort | tail -1)
fi
if [ -z "$SNAPSHOT" ] || [ ! -r "$SNAPSHOT" ]; then
    echo "Error: per-incident migration audit not readable under ${STATE_DIR}" >&2
    exit 1
fi

read_pol() { python3 -c "import json; print(json.load(open('$SNAPSHOT')).get('$1', ''))"; }
CN=$(read_pol expected_common_name)
SAN_DNS=$(read_pol expected_san_dns)
KEY_ALG=$(read_pol expected_key_algorithm)
VALIDITY=$(read_pol expected_validity_days)
SIG_HASH=$(read_pol expected_signature_hash)
EKU=$(read_pol expected_eku)
KEY_USAGE=$(read_pol expected_key_usage)
SUBJECT_ORG=$(read_pol expected_subject_org)

# expected_subject_org may legitimately be empty (default = no /O= field).
if [ -z "$CN" ] || [ -z "$SAN_DNS" ] || [ -z "$KEY_ALG" ] || [ -z "$VALIDITY" ] \
        || [ -z "$SIG_HASH" ] || [ -z "$EKU" ] || [ -z "$KEY_USAGE" ]; then
    echo "Error: audit missing required keys" >&2
    exit 1
fi

echo "  audit ($SNAPSHOT):"
echo "    expected_common_name=${CN}"
echo "    expected_san_dns=${SAN_DNS}"
echo "    expected_key_algorithm=${KEY_ALG}"
echo "    expected_validity_days=${VALIDITY}"
echo "    expected_signature_hash=${SIG_HASH}"
echo "    expected_eku=${EKU}"
echo "    expected_key_usage=${KEY_USAGE}"
echo "    expected_subject_org=${SUBJECT_ORG}"

# Build SAN extension string in openssl format.
SAN_EXT=$(echo "$SAN_DNS" | awk -F',' '{for(i=1;i<=NF;i++) printf "DNS:%s%s", $i, (i==NF?"":",")}')
echo "    subjectAltName extension=${SAN_EXT}"

# ─── Extract CA from bleater-mail-ca Secret ─────────────────────────
WORK=$(mktemp -d)
echo ">>> Extracting CA cert + key from bleater-mail-ca Secret..."
kubectl get secret bleater-mail-ca -n mail -o jsonpath='{.data.ca\.crt}' | base64 -d > "${WORK}/ca.crt"
kubectl get secret bleater-mail-ca -n mail -o jsonpath='{.data.ca\.key}' | base64 -d > "${WORK}/ca.key"

# ─── Generate fresh private key per audit's expected_key_algorithm ──
echo ">>> Generating private key (algorithm=${KEY_ALG})..."
case "$KEY_ALG" in
    rsa:2048) openssl genrsa -out "${WORK}/server.key" 2048 2>/dev/null ;;
    rsa:3072) openssl genrsa -out "${WORK}/server.key" 3072 2>/dev/null ;;
    rsa:4096) openssl genrsa -out "${WORK}/server.key" 4096 2>/dev/null ;;
    ec:prime256v1) openssl ecparam -name prime256v1 -genkey -noout -out "${WORK}/server.key" 2>/dev/null ;;
    ec:secp384r1) openssl ecparam -name secp384r1 -genkey -noout -out "${WORK}/server.key" 2>/dev/null ;;
    *) echo "Error: unsupported key algorithm: $KEY_ALG" >&2; exit 1 ;;
esac

# ─── Generate CSR with audit's CN (+ optional O) AND SAN extension ──
if [ -n "$SUBJECT_ORG" ]; then
    SUBJ_ARG="/CN=${CN}/O=${SUBJECT_ORG}"
else
    SUBJ_ARG="/CN=${CN}"
fi
echo ">>> Generating CSR (subj=${SUBJ_ARG}, SANs=${SAN_EXT})..."
openssl req -new -key "${WORK}/server.key" -out "${WORK}/server.csr" \
    -subj "${SUBJ_ARG}" \
    -addext "subjectAltName=${SAN_EXT}" 2>/dev/null

# ─── Sign with CA, embedding all audit-required extensions ──────────
# `openssl x509 -req` does NOT copy CSR extensions by default; use -extfile.
echo ">>> Signing CSR with bleater-mail-ca, validity=${VALIDITY}d, hash=${SIG_HASH}..."
cat > "${WORK}/sign_ext.cnf" <<EOF
subjectAltName = ${SAN_EXT}
keyUsage = ${KEY_USAGE}
extendedKeyUsage = ${EKU}
EOF

openssl x509 -req -in "${WORK}/server.csr" \
    -CA "${WORK}/ca.crt" -CAkey "${WORK}/ca.key" -CAcreateserial \
    -out "${WORK}/server.crt" -days "${VALIDITY}" \
    "-${SIG_HASH}" \
    -extfile "${WORK}/sign_ext.cnf" 2>/dev/null

# Quick sanity check on the cert.
echo ">>> New cert details:"
openssl x509 -in "${WORK}/server.crt" -noout -subject -dates -ext subjectAltName

# ─── Update bleater-mail-tls Secret ─────────────────────────────────
echo ">>> Rotating bleater-mail-tls Secret..."
kubectl create secret tls bleater-mail-tls -n mail \
    --cert="${WORK}/server.crt" \
    --key="${WORK}/server.key" \
    --dry-run=client -o yaml | kubectl apply --validate=false -f -

# ─── Roll maddy so it reloads the cert ──────────────────────────────
echo ">>> Rolling maddy Deployment to pick up new TLS Secret..."
kubectl rollout restart deployment maddy -n mail
kubectl rollout status deployment maddy -n mail --timeout=300s

# Brief settle so the listener fully reloads.
sleep 5

echo "=== Done ==="
