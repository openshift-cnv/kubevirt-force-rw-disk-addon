#!/bin/bash
set -euo pipefail

if [ -z "${KUBEVIRT_NAMESPACE:-}" ]; then
    if kubectl get ns openshift-cnv &>/dev/null; then
        NAMESPACE="openshift-cnv"
    else
        NAMESPACE="kubevirt"
    fi
else
    NAMESPACE="$KUBEVIRT_NAMESPACE"
fi
PVC_NAMESPACE="${PVC_NAMESPACE:-default}"
SC_NAME="scsi-wp-disks"
PV_NAME="scsi-wp-pv"
PVC_NAME="scsi-wp-pvc"
VM_NAME="${VM_NAME:-wp-test-vm}"

NODE=$(kubectl get pv "$PV_NAME" --ignore-not-found -o jsonpath='{.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]}')
if [ -z "$NODE" ]; then
    NODE=$(kubectl get pods -n "$NAMESPACE" -l kubevirt.io=virt-handler -o jsonpath='{.items[0].spec.nodeName}')
fi
HANDLER_POD=$(kubectl get pods -n "$NAMESPACE" -l kubevirt.io=virt-handler --field-selector "spec.nodeName=$NODE" -o jsonpath='{.items[0].metadata.name}')

echo "Using node: $NODE"
echo "Using virt-handler pod: $HANDLER_POD"

exec_handler() {
    kubectl exec -n "$NAMESPACE" "$HANDLER_POD" -c virt-handler -- "$@"
}

exec_handler_chroot() {
    exec_handler /usr/bin/virt-chroot --mount /proc/1/ns/mnt exec -- "$@"
}

# Delete VM
echo "Deleting VM $VM_NAME..."
kubectl delete vm -n "$PVC_NAMESPACE" "$VM_NAME" --ignore-not-found

# Delete PVC
echo "Deleting PVC $PVC_NAME..."
kubectl delete pvc -n "$PVC_NAMESPACE" "$PVC_NAME" --ignore-not-found

# Delete PV
echo "Deleting PV $PV_NAME..."
kubectl delete pv "$PV_NAME" --ignore-not-found

# Delete StorageClass
echo "Deleting StorageClass $SC_NAME..."
kubectl delete storageclass "$SC_NAME" --ignore-not-found

# Release the backing path before unloading scsi_debug.
MAP_NAME=kubevirt-scsi-wp
if exec_handler_chroot /usr/sbin/dmsetup info "$MAP_NAME" >/dev/null 2>&1; then
    if [ "$(exec_handler_chroot /usr/sbin/dmsetup info -c --noheadings -o uuid "$MAP_NAME" | xargs)" != KUBEVIRT-scsi-wp-test ]; then
        echo "ERROR: $MAP_NAME is not the test map" >&2
        exit 1
    fi
    exec_handler_chroot /usr/sbin/dmsetup --noudevsync remove --retry "$MAP_NAME"
fi

# Unload scsi_debug module
echo "Unloading scsi_debug module..."
exec_handler_chroot /usr/sbin/modprobe -r scsi_debug || echo "WARNING: Failed to unload scsi_debug (device may still be in use)"

echo ""
echo "=== Teardown complete ==="
