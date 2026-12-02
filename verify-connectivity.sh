#!/bin/bash
# Read-only check: net1 of every pod labelled sriov-test=true is a VF with the
# expected driver, and all those pods can ping each other over net1.
# Uses the current KUBECONFIG.
#
# Optional environment variables:
#   TEST_NS  namespace of the test pods     (default: sriov-test)
#   IFACE    pod interface on the VF        (default: net1)
#   DRIVER   expected VF driver             (default: igbvf)
set -eo pipefail

TEST_NS="${TEST_NS:-sriov-test}"
IFACE="${IFACE:-net1}"
DRIVER="${DRIVER:-igbvf}"
mapfile -t pods < <(kubectl -n "${TEST_NS}" get pods -l sriov-test=true \
    --field-selector=status.phase=Running -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
((${#pods[@]} > 0)) || { echo "no running test pods in ${TEST_NS}" >&2; exit 1; }

declare -A ips
printf '%-40s %-22s %-14s %-8s %s\n' POD NODE "${IFACE} IP" DRIVER PCI
for p in "${pods[@]}"; do
    node="$(kubectl -n "${TEST_NS}" get pod "${p}" -o jsonpath='{.spec.nodeName}')"
    ip="$(kubectl -n "${TEST_NS}" exec "${p}" -- ip -4 -o addr show "${IFACE}" | awk '{print $4}' | cut -d/ -f1)"
    info="$(kubectl -n "${TEST_NS}" exec "${p}" -- ethtool -i "${IFACE}")"
    drv="$(awk '/^driver/{print $2}' <<<"${info}")"
    pci="$(awk '/^bus-info/{print $2}' <<<"${info}")"
    ips["${p}"]="${ip}"
    printf '%-40s %-22s %-14s %-8s %s\n' "${p}" "${node}" "${ip:-<none>}" "${drv}" "${pci}"
    [[ -n "${ip}" ]] || { echo "FAIL: ${p} has no IPv4 address on ${IFACE}" >&2; exit 1; }
    [[ "${drv}" == "${DRIVER}" ]] || { echo "FAIL: ${p} ${IFACE} driver is ${drv}, expected ${DRIVER}" >&2; exit 1; }
done

ok=0 fail=0
for src in "${pods[@]}"; do
    for dst in "${pods[@]}"; do
        [[ "${src}" == "${dst}" ]] && continue
        if kubectl -n "${TEST_NS}" exec "${src}" -- ping -I "${IFACE}" -c 2 -W 2 "${ips[${dst}]}" >/dev/null; then
            ok=$((ok + 1))
        else
            echo "FAIL ${src} -> ${dst} (${ips[${dst}]})"
            fail=$((fail + 1))
        fi
    done
done
echo "ping OK=${ok} FAIL=${fail}"
exit $((fail > 0))
