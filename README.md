# SR-IOV device plugin → DRA with the SR-IOV Network Operator

This guide uses the built-in DRA support of the SR-IOV Network Operator. You
build the operator from `main`.

The guide sets up SR-IOV in a Metal3 cluster in device-plugin mode, then
switches the cluster to DRA, then rolls back. Every step lists the commands to
run by hand. Nothing here is a wrapper script except the read-only
[verify-connectivity.sh](verify-connectivity.sh).

This repository is standalone. You clone
[metal3-dev-env](https://github.com/metal3-io/metal3-dev-env) next to it, in a
separate folder (see [Step 0](#step-0---requirements-and-metal3-dev-env)).

## How the operator handles DRA

| Item | Operator behavior |
|---|---|
| VF creation in DRA mode | config-daemon, the same as in device-plugin mode |
| DRA driver install | operator deploys `sriov-dra-driver` (MULTUS mode, no NRI) |
| `DeviceAttributes` / `SriovResourcePolicy` | generated from `SriovNetworkNodePolicy` |
| DeviceClass | basic class plus one per `resourceName` (`sriov-igb`) with `extendedResourceName: openshift.io/sriov_igb` |
| Pod spec in DRA mode | `resources.limits: openshift.io/sriov_igb` still works (K8s 1.37: `DRAExtendedResource` stable) **or** `resourceClaims` |
| NAD | same `SriovNetwork`-generated `sriov-net` (attribute value = NAD annotation `openshift.io/sriov_igb`) |
| Switch scope | **cluster-wide**: workloads and policies removed, gate flipped, policies reapplied |
| Protection | validation webhook blocks the gate change while policies exist |

## Topology and names

```text
Host (runs metal3-dev-env)
├── kind management cluster
│   ├── Ironic, BMO, CAPI, CAPM3
│   └── local image registry 192.168.111.1:5000
├── libvirt networks
│   ├── provisioning   (virtio, from metal3-dev-env)
│   ├── external       (virtio, from metal3-dev-env)
│   └── sriovnet       (isolated L2 bridge, VF traffic only, from host/)
└── VMs node_0 .. node_4 (each has 3 NICs: provisioning, external, igb on sriovnet)
    └── target cluster "test1" (K8s v1.37.0, CRI-O, Calico)
        ├── 3 control plane nodes   (no SR-IOV use)
        └── 2 worker nodes          (SR-IOV)
            └── PF enp6s0 (igb) ──> 4 VFs (igbvf) ──> pods, interface net1
```

The VMs get SR-IOV from the QEMU `igb` NIC model. This model emulates an Intel
82576 that supports VFs. You add this NIC with `virsh` in Step 1. You do not
change metal3-dev-env itself.

The names and values that the steps use:

| What | Value |
|------|-------|
| Management cluster | kind, on the host |
| Local registry | `192.168.111.1:5000` (operator images built in Step 5) |
| Target cluster | `test1`, namespace `metal3` in the management cluster |
| Target kubeconfig | `/tmp/kubeconfig-test1.yaml` (Step 2) |
| SR-IOV worker label | `feature.node.kubernetes.io/network-sriov.capable=true` |
| PF on each worker | `enp6s0`, Intel 82576 (`8086:10c9`), emulated `igb` NIC, max 7 VFs |
| VFs on each worker | 4, Intel 82576 VF (`8086:10ca`), driver `igbvf` |
| igb NIC MAC on `node_X` | `52:54:00:5e:00:0X` |
| Operator namespace | `sriov-network-operator` (`$SRIOV_NS` in the commands) |
| Node policy | `igb-netdevice`, `resourceName: sriov_igb` |
| Extended resource | `openshift.io/sriov_igb` |
| DRA DeviceClass | `sriov-igb` (created by the operator in DRA mode) |
| Test namespace | `sriov-test` |
| NAD | `sriov-test/sriov-net` (generated from `SriovNetwork` `sriov-net`) |
| VF IP range | `10.56.0.0/24`, Whereabouts assigns `.10` to `.199` |
| Pod interface on the VF | `net1` |

## Files

| Path | Used in | Purpose |
|------|---------|---------|
| [config_sriov.sh](config_sriov.sh) | Step 1 | metal3-dev-env config (Ubuntu, K8s v1.37.0, 3 CP + 2 workers) |
| [host/sriovnet-network.xml](host/sriovnet-network.xml) | Step 1 | isolated libvirt network for VF traffic |
| [operator/values.yaml](operator/values.yaml) | Step 6 | Helm values for the operator chart (`DEV_MODE`, webhook via cert-manager) |
| [operator/node-policy.yaml](operator/node-policy.yaml) | Steps 7 to 9 | `SriovNetworkNodePolicy` `igb-netdevice` (4 VFs, `sriov_igb`) |
| [operator/sriov-network.yaml](operator/sriov-network.yaml) | Step 7 | `SriovNetwork` → NAD `sriov-test/sriov-net` |
| [workload/deployment-extended-resource.yaml](workload/deployment-extended-resource.yaml) | Steps 7 to 9 | 4 pods requesting `openshift.io/sriov_igb: 1`; used before **and** after the switch |
| [dra/resourceclaimtemplate.yaml](dra/resourceclaimtemplate.yaml) | Step 8g | claim template on the generated DeviceClass `sriov-igb` |
| [dra/deployment-claim.yaml](dra/deployment-claim.yaml) | Step 8g | 2 pods using `resourceClaims` (DRA-native variant) |
| [verify-connectivity.sh](verify-connectivity.sh) | Steps 7 to 9 | read-only: `net1` is `igbvf`, full-mesh ping |
| `.work/` (git-ignored) | Step 5 | clone of `sriov-network-operator` at `main` |

---

## Step 0 - Requirements and metal3-dev-env

Use a host that can run metal3-dev-env:

- Ubuntu with nested virtualization and passwordless `sudo` (tested on Ubuntu 24.04).
- QEMU 8.0 or later and a libvirt that knows the `igb` NIC model (tested with
  QEMU 8.2 and libvirt 10.0). Older QEMU versions do not have the `igb` model.
- `git`, `curl`, `jq` and `docker`. Step 1 installs `kubectl`.
- `kubectl` 1.31 or later, because Steps 8 and 9 use `kubectl wait --for=create`.
- `helm` 3. metal3-dev-env does not install it.

Clone metal3-dev-env next to this repository, in a separate folder:

```text
<parent>/metal3-sriov-dra   # this repository: guide, manifests, scripts
<parent>/metal3-dev-env     # Metal3 development environment
```

Run these commands from the root of this repository:

```bash
git clone https://github.com/metal3-io/metal3-dev-env.git ../metal3-dev-env
```

All later steps use these variables. Set them from the root of this
repository, and set them again in each new shell:

```bash
export SRIOV_DRA_DIR=$(pwd)
export DEV_ENV_DIR=$(cd ../metal3-dev-env && pwd)
export SRIOV_NS=sriov-network-operator
```

The `make` targets run in `$DEV_ENV_DIR`. From Step 3 to Step 9, the `kubectl`,
`helm` and script commands run in `$SRIOV_DRA_DIR`, because they use relative
paths to the manifests in this repository.

## Step 1 - Host and management cluster

Copy the config from this repository into metal3-dev-env. metal3-dev-env reads
`config_${USER}.sh` from its root folder:

```bash
cp $SRIOV_DRA_DIR/config_sriov.sh $DEV_ENV_DIR/config_${USER}.sh
cd $DEV_ENV_DIR
make install_requirements          # already-installed packages are skipped
make configure_host                # networks + node_0..4 VMs (shut off)
sudo virsh list --all
```

Create the isolated VF network and attach an emulated igb NIC (boot ROM off) to
each VM **before** inspection:

```bash
sudo virsh net-define $SRIOV_DRA_DIR/host/sriovnet-network.xml
sudo virsh net-autostart sriovnet
sudo virsh net-start sriovnet

for i in 0 1 2 3 4; do
  cat > /tmp/igb-$i.xml <<EOF
<interface type='network'>
  <mac address='52:54:00:5e:00:0$i'/>
  <source network='sriovnet'/>
  <model type='igb'/>
  <rom enabled='no'/>
</interface>
EOF
  sudo virsh attach-device node_$i /tmp/igb-$i.xml --config
done
for i in 0 1 2 3 4; do sudo virsh domiflist node_$i; done
```

Check: each VM has a third interface on `sriovnet` with model `igb`.

```bash
cd $DEV_ENV_DIR
make launch_mgmt_cluster verify
kubectl get bmh -n metal3                                   # 5 x available
for n in 0 1 2 3 4; do echo "node-$n: $(kubectl get hardwaredata -n metal3 node-$n -o json | jq -c '[.spec.hardware.nics[] | select(.mac|startswith("52:54:00:5e:00")) | {name, mac, pciAddress}]')"; done
```

Check: every BMH lists `enp6s0` with MAC `52:54:00:5e:00:0X`. Depending on the
BMO/Ironic version, inspection may omit the NIC `model` (vendor/device ID), so
filter on the MAC. Step 2 checks the `8086:10c9` ID with `lspci`.

## Step 2 - Target cluster

```bash
cd $DEV_ENV_DIR
make provision                                              # 3 CP + 2 workers, Calico
kubectl get machines -n metal3                              # all Running
```

```bash
kubectl get secret test1-kubeconfig -n metal3 -o jsonpath='{.data.value}' | base64 -d > /tmp/kubeconfig-test1.yaml
export KUBECONFIG=/tmp/kubeconfig-test1.yaml
kubectl get nodes -o wide
```

From here, all `kubectl` commands go to the target cluster. If you open a new
shell, set `KUBECONFIG` and the Step 0 variables again.

Label the workers (no NFD in this cluster), then check the PF on one of them:

```bash
for n in $(kubectl get nodes -l '!node-role.kubernetes.io/control-plane' -o name); do
  kubectl label $n feature.node.kubernetes.io/network-sriov.capable=true --overwrite
done
kubectl get nodes -L feature.node.kubernetes.io/network-sriov.capable

W=$(kubectl get nodes -l feature.node.kubernetes.io/network-sriov.capable=true -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')
ssh metal3@$W "cat /sys/class/net/enp6s0/device/sriov_totalvfs; lspci -nn | grep 10c9"   # 7, 82576
```

Steps 7 to 9 use `$W` to read the VF count on this worker. If you open a new
shell, set `W` again.

## Step 3 - Multus (thick) and Whereabouts

Multus must be v4.3.1+ for DRA (multus-cni #1492). The upstream thick
DaemonSet limits memory to 50Mi. This limit causes OOM kills when several pods
start at the same time, so the commands raise it.

```bash
cd $SRIOV_DRA_DIR
MULTUS_VERSION=$(curl -fsSL https://api.github.com/repos/k8snetworkplumbingwg/multus-cni/releases/latest | jq -r .tag_name)
WB_VERSION=$(curl -fsSL https://api.github.com/repos/k8snetworkplumbingwg/whereabouts/releases/latest | jq -r .tag_name)
echo "multus=$MULTUS_VERSION whereabouts=$WB_VERSION"

kubectl apply -f https://raw.githubusercontent.com/k8snetworkplumbingwg/multus-cni/$MULTUS_VERSION/deployments/multus-daemonset-thick.yml
kubectl -n kube-system set image ds/kube-multus-ds "*=ghcr.io/k8snetworkplumbingwg/multus-cni:$MULTUS_VERSION-thick"
kubectl -n kube-system set resources ds/kube-multus-ds -c kube-multus --requests=cpu=100m,memory=100Mi --limits=cpu=500m,memory=512Mi
kubectl -n kube-system rollout status ds/kube-multus-ds

WB=https://raw.githubusercontent.com/k8snetworkplumbingwg/whereabouts/$WB_VERSION/doc/crds
kubectl apply -f $WB/daemonset-install.yaml -f $WB/whereabouts.cni.cncf.io_ippools.yaml -f $WB/whereabouts.cni.cncf.io_overlappingrangeipreservations.yaml
kubectl -n kube-system rollout status ds/whereabouts
kubectl get clusterrole multus -o json | jq -c '.rules[] | select(.apiGroups[]=="resource.k8s.io")'   # DRA RBAC present
```

## Step 4 - cert-manager (for the operator webhooks)

The operator uses its validation webhook to block gate changes while policies
exist. The webhook needs certificates from cert-manager.

```bash
CM_VERSION=$(curl -fsSL https://api.github.com/repos/cert-manager/cert-manager/releases/latest | jq -r .tag_name)
kubectl apply -f https://github.com/cert-manager/cert-manager/releases/download/$CM_VERSION/cert-manager.yaml
kubectl -n cert-manager rollout status deploy/cert-manager
kubectl -n cert-manager rollout status deploy/cert-manager-cainjector
kubectl -n cert-manager rollout status deploy/cert-manager-webhook
```

## Step 5 - Build the operator images from `main` and push them to the dev-env registry

The host's Docker already trusts `192.168.111.1:5000`, and the nodes pull from it.
The image tag is the commit ID. Each new build gets a new tag, so the nodes
do not use an old cached image. Step 6 uses `$R` and `$TAG` from this step.

```bash
mkdir -p $SRIOV_DRA_DIR/.work && cd $SRIOV_DRA_DIR/.work
git clone https://github.com/k8snetworkplumbingwg/sriov-network-operator.git   # skip if present
cd sriov-network-operator
git checkout main && git pull --ff-only origin main

R=192.168.111.1:5000
TAG=$(git rev-parse --short HEAD)
echo "tag=$TAG"
docker build -t $R/sriov-network-operator:$TAG -f Dockerfile .
docker build -t $R/sriov-network-operator-config-daemon:$TAG -f Dockerfile.sriov-network-config-daemon .
docker build -t $R/sriov-network-operator-webhook:$TAG -f Dockerfile.webhook .
for i in sriov-network-operator sriov-network-operator-config-daemon sriov-network-operator-webhook; do docker push $R/$i:$TAG; done
curl -s http://$R/v2/_catalog | jq
```

## Step 6 - Install the operator from the chart on `main`

If you use a new shell, set `R` and `TAG` again (see Step 5).

```bash
cd $SRIOV_DRA_DIR
kubectl create namespace $SRIOV_NS
kubectl label ns $SRIOV_NS pod-security.kubernetes.io/enforce=privileged
helm install sriov-network-operator .work/sriov-network-operator/deployment/sriov-network-operator-chart \
  -n $SRIOV_NS -f operator/values.yaml \
  --set images.operator=$R/sriov-network-operator:$TAG \
  --set images.sriovConfigDaemon=$R/sriov-network-operator-config-daemon:$TAG \
  --set images.webhook=$R/sriov-network-operator-webhook:$TAG \
  --wait
```

The chart sets `enableInjector` from the same value as the webhook
(`operator.admissionControllers.enabled`). Turn the network-resources-injector
off, because it adds extended-resource limits to pods that use claims:

```bash
kubectl -n $SRIOV_NS patch sriovoperatorconfig default --type=merge -p '{"spec":{"enableInjector":false}}'
```

Do not run `helm upgrade` on this release. It sets `enableInjector` back to
`true`. If you must run it, apply the patch again.

Check:

```bash
kubectl -n $SRIOV_NS get pods -o wide
kubectl -n $SRIOV_NS get deploy sriov-network-operator -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
kubectl -n $SRIOV_NS get sriovoperatorconfig default -o jsonpath='{.spec}' | jq
kubectl get crd | grep -E 'sriovresourcepolicies|deviceattributes'
kubectl get validatingwebhookconfiguration | grep -i sriov
kubectl -n $SRIOV_NS get sriovnetworknodepolicies     # expect none (no 'default')
```

Expected: operator and webhook pods Running from `192.168.111.1:5000/...:$TAG`;
config-daemon on both workers; both DRA CRDs installed; `enableInjector: false`;
`featureGates` empty (device-plugin mode).

## How to wait for node configuration

Steps 7 to 9 apply or delete the node policy, and then wait for the
config-daemon. After a change, the old `Succeeded` status can stay for some
seconds. Thus each wait has two parts:

1. Wait for the expected VF count on `$W`, `4` after an apply or `0` after a delete.
2. Wait until all `SriovNetworkNodeState` objects are `Succeeded`.

```bash
# VFS=4 after an apply, VFS=0 after a delete
until [ "$(ssh metal3@$W cat /sys/class/net/enp6s0/device/sriov_numvfs)" = "$VFS" ]; do sleep 5; done
kubectl -n $SRIOV_NS wait sriovnetworknodestates --all --for=jsonpath='{.status.syncStatus}'=Succeeded --timeout=600s
```

The steps below show these two commands in full.

## Step 7 - Baseline: device-plugin mode

```bash
cd $SRIOV_DRA_DIR
kubectl create namespace sriov-test
kubectl apply -f operator/node-policy.yaml -f operator/sriov-network.yaml

until [ "$(ssh metal3@$W cat /sys/class/net/enp6s0/device/sriov_numvfs)" = "4" ]; do sleep 5; done
kubectl -n $SRIOV_NS wait sriovnetworknodestates --all --for=jsonpath='{.status.syncStatus}'=Succeeded --timeout=600s
kubectl get nodes -l feature.node.kubernetes.io/network-sriov.capable=true -o custom-columns=NAME:.metadata.name,VF:.status.allocatable.openshift\\.io/sriov_igb
kubectl -n sriov-test get net-attach-def sriov-net -o jsonpath='{.metadata.annotations}' | jq

kubectl apply -f workload/deployment-extended-resource.yaml
kubectl -n sriov-test rollout status deploy/sriov-app
./verify-connectivity.sh
kubectl -n sriov-test exec deploy/sriov-app -- env | grep PCIDEVICE
```

Pass: 4 VFs per worker, 4 pods (2 per worker), 12/12 ping, `PCIDEVICE_OPENSHIFT_IO_SRIOV_IGB` set.

If the `VF` column shows less than 4, wait some seconds. The device plugin
can report the VFs after the node state is `Succeeded`.

## Step 8 - Switch to DRA (cluster-wide)

Steps 8 and 9 follow the switch procedure in the operator documentation:
[Dynamic Resource Allocation (`dynamicResourceAllocation`)](https://github.com/k8snetworkplumbingwg/sriov-network-operator/blob/main/doc/advanced-features.md#6-dynamic-resource-allocation-dynamicresourceallocation).

```bash
cd $SRIOV_DRA_DIR
```

**8a. Stop SR-IOV workloads and keep them stopped**

```bash
kubectl -n sriov-test scale deploy/sriov-app --replicas=0
kubectl -n sriov-test wait --for=delete pod -l app=sriov-app --timeout=180s
```

**8b. Save and remove all node policies, then wait for node cleanup**

```bash
kubectl -n $SRIOV_NS get sriovnetworknodepolicies -o yaml > /tmp/sriov-policies-backup.yaml
kubectl -n $SRIOV_NS delete sriovnetworknodepolicies --all

until [ "$(ssh metal3@$W cat /sys/class/net/enp6s0/device/sriov_numvfs)" = "0" ]; do sleep 5; done
kubectl -n $SRIOV_NS wait sriovnetworknodestates --all --for=jsonpath='{.status.syncStatus}'=Succeeded --timeout=600s
```

**8c. Check that the webhook guard works (optional).** Apply the policy again,
try the switch (the webhook must **reject** it), then delete the policy again.
The webhook only checks that no policies exist. It does not check that node
cleanup is complete. Thus wait for cleanup again before you go to 8d:

```bash
kubectl apply -f operator/node-policy.yaml
kubectl -n $SRIOV_NS patch sriovoperatorconfig default --type=merge -p '{"spec":{"featureGates":{"dynamicResourceAllocation":true}}}'   # expect: denied
kubectl -n $SRIOV_NS delete sriovnetworknodepolicy igb-netdevice

sleep 15   # let the config-daemon start on the apply and the delete
until [ "$(ssh metal3@$W cat /sys/class/net/enp6s0/device/sriov_numvfs)" = "0" ]; do sleep 5; done
kubectl -n $SRIOV_NS wait sriovnetworknodestates --all --for=jsonpath='{.status.syncStatus}'=Succeeded --timeout=600s
```

**8d. Flip the gate and wait for the provider swap** (commands from the operator documentation)

```bash
kubectl -n $SRIOV_NS patch sriovoperatorconfig default --type=merge -p '{"spec":{"featureGates":{"dynamicResourceAllocation":true}}}'
kubectl -n $SRIOV_NS wait --for=delete daemonset/sriov-device-plugin --timeout=300s
kubectl -n $SRIOV_NS wait --for=delete pod -l app=sriov-device-plugin --timeout=300s
kubectl -n $SRIOV_NS wait --for=create daemonset/sriov-dra-driver --timeout=300s
kubectl -n $SRIOV_NS rollout status daemonset/sriov-dra-driver --timeout=300s
kubectl -n $SRIOV_NS get pods -l app=sriov-dra-driver -o wide
kubectl get deviceclass
```

Expected: no device-plugin DaemonSet or pods; `sriov-dra-driver` Ready on both
workers; basic DeviceClass `sriovnetwork.k8snetworkplumbingwg.io`.

**8e. Apply the same policy again and check the generated DRA objects**

```bash
kubectl apply -f operator/node-policy.yaml

until [ "$(ssh metal3@$W cat /sys/class/net/enp6s0/device/sriov_numvfs)" = "4" ]; do sleep 5; done
kubectl -n $SRIOV_NS wait sriovnetworknodestates --all --for=jsonpath='{.status.syncStatus}'=Succeeded --timeout=600s

kubectl -n $SRIOV_NS get deviceattributes,sriovresourcepolicies -o wide
kubectl -n $SRIOV_NS get deviceattributes -o yaml | grep -A3 attributes:
kubectl get deviceclass sriov-igb -o yaml                       # extendedResourceName: openshift.io/sriov_igb
kubectl get resourceslices -o custom-columns=NODE:.spec.nodeName,DRIVER:.spec.driver,DEVICES:.spec.devices[*].name
kubectl get nodes -o custom-columns=NAME:.metadata.name,VF:.status.allocatable.openshift\\.io/sriov_igb   # no device-plugin resource now
```

Expected: `DeviceAttributes` with `k8s.cni.cncf.io/resourceName: openshift.io/sriov_igb`;
one `SriovResourcePolicy` per worker (named after the node); DeviceClass `sriov-igb`;
4 devices per worker in ResourceSlices.

**8f. Bring back the unchanged workload (extended-resource request via DRA)**

```bash
kubectl -n sriov-test scale deploy/sriov-app --replicas=4
kubectl -n sriov-test rollout status deploy/sriov-app
kubectl -n sriov-test get resourceclaims                         # claims created by the scheduler
kubectl -n sriov-test get pod -l app=sriov-app -o jsonpath='{.items[0].status.extendedResourceClaimStatus}' | jq
./verify-connectivity.sh
kubectl -n sriov-test exec deploy/sriov-app -- env | grep -E 'PCIDEVICE|SRIOVNETWORK'
```

Pass: pods Running with no spec change, 12/12 ping, VFs allocated by DRA.
`PCIDEVICE_*` variables are gone in DRA mode. The pods get `SRIOVNETWORK_*`
variables. Applications that read `PCIDEVICE_*` must change.

**8g. DRA-native workload (claim template)**

```bash
kubectl -n sriov-test scale deploy/sriov-app --replicas=2       # free 4 VFs
kubectl apply -f dra/resourceclaimtemplate.yaml -f dra/deployment-claim.yaml
kubectl -n sriov-test rollout status deploy/sriov-app-claim
kubectl -n sriov-test get resourceclaims -o wide
./verify-connectivity.sh                                         # both deployments, full mesh
```

## Step 9 - Rollback to device plugin

**9a. Stop the workloads and release their claims while the DRA driver still runs**

```bash
cd $SRIOV_DRA_DIR
kubectl -n sriov-test delete deploy sriov-app-claim
kubectl -n sriov-test scale deploy/sriov-app --replicas=0
kubectl -n sriov-test wait --for=delete pod -l sriov-test=true --timeout=180s
kubectl -n sriov-test get resourceclaims                         # must be empty
```

**9b. Remove the policies and wait for node cleanup**

```bash
kubectl -n $SRIOV_NS delete sriovnetworknodepolicies --all

until [ "$(ssh metal3@$W cat /sys/class/net/enp6s0/device/sriov_numvfs)" = "0" ]; do sleep 5; done
kubectl -n $SRIOV_NS wait sriovnetworknodestates --all --for=jsonpath='{.status.syncStatus}'=Succeeded --timeout=600s
```

**9c. Flip the gate back and wait for the provider swap**

```bash
kubectl -n $SRIOV_NS patch sriovoperatorconfig default --type=merge -p '{"spec":{"featureGates":{"dynamicResourceAllocation":false}}}'
kubectl -n $SRIOV_NS wait --for=delete daemonset/sriov-dra-driver --timeout=300s
kubectl -n $SRIOV_NS wait --for=delete pod -l app=sriov-dra-driver --timeout=300s
kubectl -n $SRIOV_NS wait --for=create daemonset/sriov-device-plugin --timeout=300s
kubectl -n $SRIOV_NS rollout status daemonset/sriov-device-plugin --timeout=300s
```

**9d. Apply the policy again and bring back the workload**

```bash
kubectl apply -f operator/node-policy.yaml

until [ "$(ssh metal3@$W cat /sys/class/net/enp6s0/device/sriov_numvfs)" = "4" ]; do sleep 5; done
kubectl -n $SRIOV_NS wait sriovnetworknodestates --all --for=jsonpath='{.status.syncStatus}'=Succeeded --timeout=600s
kubectl get nodes -l feature.node.kubernetes.io/network-sriov.capable=true -o custom-columns=NAME:.metadata.name,VF:.status.allocatable.openshift\\.io/sriov_igb   # 4 per worker

kubectl -n sriov-test scale deploy/sriov-app --replicas=4
kubectl -n sriov-test rollout status deploy/sriov-app
./verify-connectivity.sh
kubectl -n sriov-test exec deploy/sriov-app -- env | grep PCIDEVICE
```

Pass: the same result as Step 7.

## Cleanup

```bash
cd $DEV_ENV_DIR && make clean
sudo virsh net-destroy sriovnet; sudo virsh net-undefine sriovnet
rm -rf /tmp/manifests /tmp/kubeconfig-test1.yaml   # make clean leaves these
rm -f /tmp/igb-*.xml /tmp/sriov-policies-backup.yaml
rm -f $DEV_ENV_DIR/config_${USER}.sh               # optional: remove the copied config
rm -rf $SRIOV_DRA_DIR/.work                        # optional: remove the operator clone
```
