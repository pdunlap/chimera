#!/bin/bash
# Runs inside the chimera-dev container, started the way the KVM shard starts
# it (docker run --privileged).  Probes Soft-RoCE in a netns on the runner's
# kernel, then host<->guest over a TAP the way kvm_test_wrapper.sh wires it.
set -x
uname -a
rdma system show
rdma link show
ls -l /dev/infiniband

apt-get -qq update && apt-get -y -qq --no-install-recommends install rdmacm-utils ibverbs-utils >/dev/null
command -v rping ibv_devinfo

echo "=== veth in a netns ==="
ip netns add rxeprobe
ip link add vp0 type veth peer name vp1
ip link set vp1 netns rxeprobe
ip addr add 192.0.2.1/24 dev vp0; ip link set vp0 up
ip netns exec rxeprobe ip addr add 192.0.2.2/24 dev vp1
ip netns exec rxeprobe ip link set vp1 up
ip netns exec rxeprobe ip link set lo up
ip netns exec rxeprobe rdma link add rxe_ns type rxe netdev vp1; echo "netns rdma link add rc=$?"
ip netns exec rxeprobe rdma link show
rdma link add rxe_root type rxe netdev vp0; echo "root-ns rdma link add rc=$?"
rdma link show
ip netns exec rxeprobe bash -c 'ulimit -l unlimited; rping -s -a 192.0.2.2 -p 7471 -C 3' &
sleep 2
ulimit -l unlimited
timeout 30 rping -c -a 192.0.2.2 -p 7471 -C 3 -v; echo "veth rping (root ns -> netns) rc=$?"
wait
rdma link delete rxe_root
ip netns exec rxeprobe rdma link delete rxe_ns
ip netns delete rxeprobe
ip link delete vp0 2>/dev/null

GUEST_B64=$(base64 -w0 /workspace/.github/rxe-probe/guest.sh)
TEST_CMD="echo ${GUEST_B64} | base64 -d > /tmp/g.sh && sh /tmp/g.sh"

for img in ubuntu2404 ubuntu2604; do
    echo "=== guest ${img} ==="
    dir=/kvm/${img}
    KVM_IMAGE_VERSION=v1.9.0 bash /workspace/kvm/fetch_vm_image.sh "$dir" "$img" || { echo "fetch ${img} failed"; continue; }
    ns=kvmrxe_${img}
    ip netns add "$ns"
    ip netns exec "$ns" ip link set lo up
    ip netns exec "$ns" ip tuntap add dev tap0 mode tap
    ip netns exec "$ns" ip addr add 10.0.0.1/24 dev tap0
    ip netns exec "$ns" ip link set tap0 up
    ip netns exec "$ns" rdma link add rxe_tap type rxe netdev tap0; echo "host tap rdma link add rc=$?"
    ip netns exec "$ns" rdma link show
    ip netns exec "$ns" bash -c 'ulimit -l unlimited; exec timeout 200 rping -s -a 10.0.0.1 -p 7471 -C 3 -v' &
    rping_pid=$!
    log=$(mktemp)
    ip netns exec "$ns" timeout 240 qemu-system-x86_64 \
        -enable-kvm -smp 2 -m 1G -cpu host \
        -kernel "$dir/vmlinuz" \
        -M microvm,acpi=on,rtc=on,pit=on,pcie=on \
        -nodefaults \
        -drive file="$dir/rootfs.qcow2",if=virtio,format=qcow2,snapshot=on \
        -netdev tap,id=net0,ifname=tap0,script=no,downscript=no \
        -device virtio-net-pci,netdev=net0,romfile="" \
        -serial file:"$log" -nographic -no-reboot \
        -append "root=/dev/vda rw console=ttyS0 net.ifnames=0 biosdevname=0 mitigations=off tsc=reliable panic=-1 test_cmd=\"${TEST_CMD}\" init=/init.sh"
    echo "qemu rc=$?"
    cat "$log"
    kill "$rping_pid" 2>/dev/null; wait "$rping_pid"; echo "host rping server rc=$?"
    ip netns exec "$ns" rdma link delete rxe_tap 2>/dev/null
    ip netns delete "$ns"
    rm -rf "$dir"
done
exit 0
