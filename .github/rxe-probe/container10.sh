#!/bin/bash
# Round 10: two guests on a bridge in one netns.  Server guest (10.0.0.2) runs
# chimera chrooted from the runtime disk; client guest (10.0.0.3) mounts it
# over TCP and RDMA.  Each guest has its own rxe device on its own eth0.
set -x
qemu_guest() {   # ns tap ip test_cmd log
    ip netns exec "$1" timeout 420 qemu-system-x86_64 \
        -enable-kvm -smp 2 -m 2G -cpu host \
        -kernel "$dir/vmlinuz" \
        -M microvm,acpi=on,rtc=on,pit=on,pcie=on \
        -nodefaults \
        -drive file="$dir/rootfs.qcow2",if=virtio,format=qcow2,snapshot=on \
        -drive file=/workspace/rtimg/rt.img,if=virtio,format=raw,snapshot=on \
        -netdev tap,id=net0,ifname="$2",script=no,downscript=no \
        -device virtio-net-pci,netdev=net0,romfile="",mac="$6" \
        -serial file:"$5" -nographic -no-reboot \
        -append "root=/dev/vda rw console=ttyS0 net.ifnames=0 biosdevname=0 mitigations=off tsc=reliable panic=-1 guest_ip=$3 test_cmd=\"$4\" init=/init.sh"
}
for img in ubuntu2604 ubuntu2404; do
    echo "=== guests ${img} ==="
    dir=/kvm/${img}
    KVM_IMAGE_VERSION=v1.9.0 bash /workspace/kvm/fetch_vm_image.sh "$dir" "$img" || { echo "fetch ${img} failed"; continue; }
    ns=kvm2_${img}
    ip netns add "$ns"
    ip netns exec "$ns" ip link set lo up
    ip netns exec "$ns" ip link add br0 type bridge
    ip netns exec "$ns" ip link set br0 type bridge stp_state 0 forward_delay 0
    ip netns exec "$ns" ip addr add 10.0.0.1/24 dev br0
    ip netns exec "$ns" ip link set br0 up
    for t in tapS tapC; do
        ip netns exec "$ns" ip tuntap add dev "$t" mode tap
        ip netns exec "$ns" ip link set "$t" master br0
        ip netns exec "$ns" ip link set "$t" up
    done
    slog=$(mktemp); clog=$(mktemp)
    qemu_guest "$ns" tapS 10.0.0.2 "mkdir -p /rt && mount /dev/vdb /rt && sh /rt/probe/guest-server.sh" "$slog" 52:54:00:00:00:02 &
    spid=$!
    qemu_guest "$ns" tapC 10.0.0.3 "mkdir -p /rt && mount /dev/vdb /rt && sh /rt/probe/guest-client.sh" "$clog" 52:54:00:00:00:03
    echo "client qemu rc=$?"
    sleep 15
    kill "$spid" 2>/dev/null; wait "$spid"
    echo "##### CLIENT GUEST #####"; cat "$clog"
    echo "##### SERVER GUEST #####"; cat "$slog"
    ip netns delete "$ns"
    rm -rf "$dir"
done
exit 0
