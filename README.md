# kubevirt-force-rw-disk-addon

This add-on lets a KubeVirt VM start with a passive SAN LUN exposed through a read-only multipath map, such as a Dell PowerMax disaster recovery replica. Use it when the guest needs to stay running across a storage role swap.

## When it applies

Check the host block device that backs the VM volume, typically `/dev/mapper/<map>`. Two conditions must hold while the replica is passive:

- The device accepts an `O_RDWR` open from QEMU.
- `blockdev --getro` on that device returns `1`.

QEMU opens the device and then checks its read-only status with `BLKROGET`. The add-on intercepts that ioctl and returns writable. A failure during the open itself, such as `EROFS` on a write-protected SCSI path, occurs before the add-on can help.

The host and array still enforce write protection. After promotion, guest writes can succeed in the running VM once the host storage path accepts writes. Recovery time depends on the storage stack and the guest's handling of I/O errors.

## Configure a VM

Install the webhook for your platform, then add the annotation under `spec.template.metadata.annotations` so it applies to newly created launcher pods. This VM excerpt attaches a block-mode PVC as a SCSI LUN:

```yaml
apiVersion: kubevirt.io/v1
kind: VirtualMachine
metadata:
  name: my-vm
spec:
  template:
    metadata:
      annotations:
        kubevirt.io/force-rw-disk: "true"
    spec:
      domain:
        devices:
          disks:
            - name: datadisk
              lun:
                bus: scsi
              errorPolicy: report
      volumes:
        - name: datadisk
          persistentVolumeClaim:
            claimName: my-write-protected-lun
```

Use `errorPolicy: report` to pass write errors to the guest so its applications can handle them while the replica is passive. The `stop` policy can pause the VM on a write error.

## Scope and prerequisites

- Use a cluster with KubeVirt 1.0 or later installed and amd64 compute nodes for the distributed images.
- On annotated launcher pods, the mutating webhook injects an init container that copies the shared library into a shared volume. The compute container loads it through `/etc/ld.so.preload`. This setup does not require the KubeVirt Sidecar feature gate.
- The annotation applies to the whole VM. Processes loading the library in the compute container receive a writable result for every `BLKROGET` request, including requests for other attached disks.
- The webhook uses `failurePolicy: Ignore`. If it is unavailable, pod admission can proceed without the library and QEMU can still reject the LUN.

## Install from release

Download the release manifest from the [GitHub Releases](https://github.com/openshift-cnv/kubevirt-force-rw-disk-addon/releases) page and apply it:

**OpenShift:**

```bash
kubectl apply -f https://github.com/openshift-cnv/kubevirt-force-rw-disk-addon/releases/latest/download/force-rw-disk-addon-openshift.yaml
```

**Kubernetes** (requires [cert-manager](https://cert-manager.io/docs/installation/)):

```bash
kubectl apply -f https://github.com/cert-manager/cert-manager/releases/latest/download/cert-manager.yaml
kubectl apply -f https://github.com/openshift-cnv/kubevirt-force-rw-disk-addon/releases/latest/download/force-rw-disk-addon-kubernetes.yaml
```

To install a specific version, use `/releases/download/<tag>/<manifest>.yaml` in place of `/releases/latest/download/<manifest>.yaml`.

## Build and deploy from source

Build the webhook with Go and run its tests with `make build` and `make test`. To deploy your own images, build and push both images with Podman to a registry the cluster can pull from:

```bash
make images IMAGE_REGISTRY=quay.io/myorg IMAGE_TAG=v1.0.0
make push IMAGE_REGISTRY=quay.io/myorg IMAGE_TAG=v1.0.0
```


**OpenShift** (uses serving-cert annotation for TLS, no cert-manager required):

```bash
make deploy-openshift IMAGE_REGISTRY=quay.io/myorg IMAGE_TAG=v1.0.0
```

**Kubernetes** (requires [cert-manager](https://cert-manager.io/docs/installation/)):

```bash
make deploy-kubernetes IMAGE_REGISTRY=quay.io/myorg IMAGE_TAG=v1.0.0
```

## Testing with a simulated write-protected LUN

Use a test node with the `scsi_debug` and device-mapper multipath kernel modules and the host tools `dmsetup` and `blockdev`. The scripts use a privileged virt-handler pod to configure the host. Setup loads `scsi_debug` with `wp=1`, creates a read-only single-path multipath map, and checks that the map accepts a read-write open while reporting read-only. It exposes the map through a local block PV pinned to that node.

```bash
./hack/wp-setup.sh
./hack/wp-create-vm.sh
kubectl get vmi -n default wp-test-vm -w
```

Once the VMI is running, check the compute container log for the intercepted ioctl. These examples use the default namespace and VM name. If you override `PVC_NAMESPACE` or `VM_NAME`, use those values in the kubectl commands.

```bash
vmi_uid=$(kubectl get vmi -n default wp-test-vm -o jsonpath='{.metadata.uid}')
kubectl logs -n default -l "kubevirt.io/created-by=$vmi_uid" -c compute --tail=-1 | grep blkro_override
```

This exercises startup with a passive LUN. Verifying recovery after a role swap requires promoting the backing storage and checking guest writes on the same running VM. To remove the test VM, storage resources, map, and simulated device, run `./hack/wp-teardown.sh`.

## Generate release manifests

For CI pipelines that produce release artifacts:

```bash
make -s manifests-openshift IMAGE_REGISTRY=quay.io/myorg IMAGE_TAG=v1.0.0 > release-openshift.yaml
make -s manifests-kubernetes IMAGE_REGISTRY=quay.io/myorg IMAGE_TAG=v1.0.0 > release-kubernetes.yaml
```

## Uninstall

For a release installation, run `kubectl delete -f` with the same versioned add-on manifest used for installation. From a source checkout, use the target for your platform.

```bash
make undeploy-openshift    # OpenShift
make undeploy-kubernetes   # upstream Kubernetes
```
