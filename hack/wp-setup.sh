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

# Find a worker node with a virt-handler pod
NODE=$(kubectl get pods -n "$NAMESPACE" -l kubevirt.io=virt-handler -o jsonpath='{.items[0].spec.nodeName}')
HANDLER_POD=$(kubectl get pods -n "$NAMESPACE" -l kubevirt.io=virt-handler --field-selector "spec.nodeName=$NODE" -o jsonpath='{.items[0].metadata.name}')

echo "Using node: $NODE"
echo "Using virt-handler pod: $HANDLER_POD"

exec_handler() {
    kubectl exec -n "$NAMESPACE" "$HANDLER_POD" -c virt-handler -- "$@"
}

exec_handler_chroot() {
    exec_handler /usr/bin/virt-chroot --mount /proc/1/ns/mnt exec -- "$@"
}

# Load scsi_debug kernel module with write-protect enabled
echo "Loading scsi_debug module with write-protect..."
exec_handler_chroot /usr/sbin/modprobe scsi_debug dev_size_mb=8 wp=1

# Wait for the device to appear and find its address/path
echo "Waiting for SCSI device..."
for i in $(seq 1 20); do
    MODEL_PATH=$(exec_handler_chroot /bin/sh -c '/bin/grep -l scsi_debug /sys/bus/scsi/devices/*/model' 2>/dev/null || true)
    if [ -n "$MODEL_PATH" ]; then
        break
    fi
    sleep 1
done

if [ -z "$MODEL_PATH" ]; then
    echo "ERROR: scsi_debug device did not appear"
    exit 1
fi

ADDRESS=$(echo "$MODEL_PATH" | tr '/' '\n' | sed -n '6p')
BLOCK_DEV=$(exec_handler_chroot /bin/ls "/sys/bus/scsi/devices/${ADDRESS}/block" | tr -d '[:space:]')
DEVICE="/dev/${BLOCK_DEV}"

echo "SCSI device address: $ADDRESS"
echo "Block device: $DEVICE"

# Use one path to exercise the same kernel target as a multipath LUN.
MAP_NAME=kubevirt-scsi-wp
MAP_UUID=KUBEVIRT-scsi-wp-test
echo "Checking write protection on $DEVICE..."
if [ "$(exec_handler_chroot /usr/sbin/blockdev --getro "$DEVICE")" != 1 ]; then
    echo "ERROR: $DEVICE is writable. Check whether scsi_debug was already loaded without wp=1." >&2
    exit 1
fi
echo "Reading size and device number for $DEVICE..."
SECTORS=$(exec_handler_chroot /usr/sbin/blockdev --getsz "$DEVICE")
DEVNO=$(exec_handler_chroot /bin/cat "/sys/class/block/$BLOCK_DEV/dev")
TABLE="0 $SECTORS multipath 0 0 1 1 round-robin 0 1 1 $DEVNO 1"
echo "Looking up multipath map $MAP_NAME..."
if ! exec_handler_chroot /usr/sbin/dmsetup info "$MAP_NAME" >/dev/null 2>&1; then
    echo "Creating read-only multipath map $MAP_NAME..."
    # The handler may use a different IPC namespace from host udev.
    exec_handler_chroot /usr/sbin/dmsetup --noudevsync create "$MAP_NAME" --uuid "$MAP_UUID" --readonly --table "$TABLE"
fi
echo "Verifying multipath table for $MAP_NAME..."
if [ "$(exec_handler_chroot /usr/sbin/dmsetup info -c --noheadings -o uuid "$MAP_NAME" | xargs)" != "$MAP_UUID" ] ||
   [ "$(exec_handler_chroot /usr/sbin/dmsetup table "$MAP_NAME" | xargs)" != "$TABLE" ]; then
    echo "ERROR: Existing $MAP_NAME does not match the requested test map." >&2
    exit 1
fi
echo "Creating device node for $MAP_NAME..."
exec_handler_chroot /usr/sbin/dmsetup mknodes "$MAP_NAME"
DEVICE="/dev/mapper/$MAP_NAME"
echo "Checking write protection on $DEVICE..."
RO=$(exec_handler_chroot /usr/sbin/blockdev --getro "$DEVICE")
if [ "$RO" != 1 ]; then
    echo "ERROR: Expected BLKROGET=1 on $DEVICE" >&2
    exit 1
fi
# Open the existing block device O_RDWR and close it without writing.
echo "Testing read-write open on $DEVICE..."
exec_handler_chroot /bin/sh -c 'test -b "$1" && exec 3<>"$1"' sh "$DEVICE"

# Create StorageClass
echo "Creating StorageClass $SC_NAME..."
kubectl apply -f - <<EOF
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: $SC_NAME
provisioner: kubernetes.io/no-provisioner
volumeBindingMode: WaitForFirstConsumer
EOF

# Create namespace if it doesn't exist
kubectl get ns "$PVC_NAMESPACE" >/dev/null 2>&1 || kubectl create ns "$PVC_NAMESPACE"

# Create PV
echo "Creating PV $PV_NAME..."
kubectl apply -f - <<EOF
apiVersion: v1
kind: PersistentVolume
metadata:
  name: $PV_NAME
spec:
  capacity:
    storage: 8Mi
  storageClassName: $SC_NAME
  volumeMode: Block
  accessModes:
    - ReadWriteOnce
  nodeAffinity:
    required:
      nodeSelectorTerms:
        - matchExpressions:
            - key: kubernetes.io/hostname
              operator: In
              values:
                - "$NODE"
  local:
    path: "$DEVICE"
EOF

# Create PVC
echo "Creating PVC $PVC_NAME in namespace $PVC_NAMESPACE..."
kubectl apply -f - <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: $PVC_NAME
  namespace: $PVC_NAMESPACE
spec:
  storageClassName: $SC_NAME
  volumeMode: Block
  accessModes:
    - ReadWriteOnce
  resources:
    requests:
      storage: 8Mi
EOF

echo ""
echo "=== Setup complete ==="
echo "Node:           $NODE"
echo "SCSI address:   $ADDRESS"
echo "Device:         $DEVICE"
echo "Read-only:      $RO"
echo "StorageClass:   $SC_NAME"
echo "PV:             $PV_NAME"
echo "PVC:            $PVC_NAMESPACE/$PVC_NAME"
echo ""
echo "To create a test VM:  ./hack/wp-create-vm.sh"
echo "To tear down:         ./hack/wp-teardown.sh"
