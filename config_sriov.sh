#!/bin/bash
# metal3-dev-env settings. Copy this file to the root of your metal3-dev-env
# clone as config_${USER}.sh before you run make (see README.md, Step 1).

export IMAGE_OS=ubuntu
export EPHEMERAL_CLUSTER=kind
# K8s 1.37 or later: the guide needs DRAExtendedResource as stable (Step 8f)
export KUBERNETES_VERSION=v1.37.0
export NUM_NODES=5
export CONTROL_PLANE_MACHINE_COUNT=3
export WORKER_MACHINE_COUNT=2
export TARGET_NODE_MEMORY=4096
export CNI_PROVIDER=calico
