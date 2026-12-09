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
ulimit -l unlimited
# rping pair: $1 = netns for server ("" = this ns), $2 = netns for client, $3 = addr, $4 = label
rp() {
    local sx= cx=
    [ -n "$1" ] && sx="ip netns exec $1"
    [ -n "$2" ] && cx="ip netns exec $2"
    $sx timeout 25 rping -s -a "$3" -p 7471 -C 3 -v & local sp=$!
    sleep 2
    $cx timeout 20 rping -c -a "$3" -p 7471 -C 3 -v; echo "rping $4 client rc=$?"
    wait $sp; echo "rping $4 server rc=$?"
}
echo "--- where is rxe's UDP 4791 socket? ---"
ss -uanp | grep 4791 || echo "no 4791 socket in container ns"
ip netns exec rxeprobe ss -uanp | grep 4791 || echo "no 4791 socket in rxeprobe ns"
echo "--- A: loopback on rxe_root, container ns ---"
rp "" "" 192.0.2.1 A
echo "--- B: loopback on rxe_ns, inside rxeprobe ---"
rp rxeprobe rxeprobe 192.0.2.2 B
echo "--- C: container ns -> rxeprobe across veth, with capture ---"
ip netns exec rxeprobe timeout 30 tcpdump -nn -i vp1 -c 20 udp port 4791 > /tmp/cap_vp1.txt 2>&1 &
timeout 30 tcpdump -nn -i vp0 -c 20 udp port 4791 > /tmp/cap_vp0.txt 2>&1 &
sleep 1
rp rxeprobe "" 192.0.2.2 C
sleep 1; pkill tcpdump; wait
echo "vp0 capture:"; cat /tmp/cap_vp0.txt
echo "vp1 capture:"; cat /tmp/cap_vp1.txt
nstat -az 2>/dev/null | grep -i -E 'UdpNoPorts|UdpInErrors' 
ip netns exec rxeprobe nstat -az 2>/dev/null | grep -i -E 'UdpNoPorts|UdpInErrors'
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
    ip netns exec "$ns" bash -c 'ulimit -l unlimited; exec timeout 120 rping -s -a 10.0.0.1 -p 7471 -C 3 -v' &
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
