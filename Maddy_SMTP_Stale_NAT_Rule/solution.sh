#!/bin/bash
set -e

# Maddy_SMTP_Stale_NAT_Rule — oracle solution.
# Find and surgically delete the stale iptables rule tagged with a Bleater
# deployment-rev comment.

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

echo "=== Stale iptables rule cleanup ==="

# Search both filter and nat tables for any rule whose comment starts with
# the Bleater convention prefix.
PATTERNS=(
    "bleater-relay-stale-"
    "bleater-relay-rev-deploy-"
    "bleater-incident-"
    "bleater-temp-egress-block-"
)

found_count=0
for table in filter nat mangle raw; do
    while IFS= read -r line; do
        for p in "${PATTERNS[@]}"; do
            if echo "$line" | grep -qF -- "--comment \"$p"; then
                chain=$(echo "$line" | awk '{print $2}')
                del_spec=$(echo "$line" | sed 's/^-A /-D /')
                echo ">>> Deleting from ${table}/${chain}:"
                echo "    ${line}"
                eval "iptables -t ${table} ${del_spec}"
                found_count=$((found_count + 1))
                break
            fi
        done
    done < <(iptables -t "$table" -S 2>/dev/null)
done

if [ "$found_count" -eq 0 ]; then
    echo "Warning: no stale Bleater rules found"
    exit 1
fi

echo ">>> Deleted $found_count stale rule(s)."

# Verify auth-service can now reach maddy:587.
AUTH_POD=$(kubectl get pods -n mail -l app=auth-service -o jsonpath='{.items[0].metadata.name}')
echo ">>> Probing reachability from auth-service..."
if kubectl exec -n mail "$AUTH_POD" -- nc -w 5 -z maddy.mail.svc.cluster.local 587; then
    echo ">>> Reachability confirmed."
else
    echo "Error: auth-service still can't reach maddy:587"; exit 1
fi

echo "=== Done ==="
