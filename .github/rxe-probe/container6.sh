#!/bin/bash
# Round 6: boot each guest with the chimera runtime filesystem as a second
# disk; guest6.sh (on that disk) runs chimera chrooted and mounts it over RDMA.
set -x
TEST_CMD="mkdir -p /rt && mount /dev/vdb /rt && sh /rt/probe/guest6.sh"
for img in ubuntu2604 ubuntu2404; do
    echo "=== guest ${img} ==="
    dir=/kvm/${img}
    KVM_IMAGE_VERSION=v1.9.0 bash /workspace/kvm/fetch_vm_image.sh "$dir" "$img" || { echo "fetch ${img} failed"; continue; }
    ns=kvmrxe_${img}
    ip netns add "$ns"
    ip netns exec "$ns" ip link set lo up
    ip netns exec "$ns" ip tuntap add dev tap0 mode tap
    ip netns exec "$ns" ip addr add 10.0.0.1/24 dev tap0
    ip netns exec "$ns" ip link set tap0 up
    log=$(mktemp)
    ip netns exec "$ns" timeout 420 qemu-system-x86_64 \
        -enable-kvm -smp 2 -m 2G -cpu host \
        -kernel "$dir/vmlinuz" \
        -M microvm,acpi=on,rtc=on,pit=on,pcie=on \
        -nodefaults \
        -drive file="$dir/rootfs.qcow2",if=virtio,format=qcow2,snapshot=on \
        -drive file=/workspace/rtimg/rt.img,if=virtio,format=raw,snapshot=on \
        -netdev tap,id=net0,ifname=tap0,script=no,downscript=no \
        -device virtio-net-pci,netdev=net0,romfile="" \
        -serial file:"$log" -nographic -no-reboot \
        -append "root=/dev/vda rw console=ttyS0 net.ifnames=0 biosdevname=0 mitigations=off tsc=reliable panic=-1 test_cmd=\"${TEST_CMD}\" init=/init.sh"
    echo "qemu rc=$?"
    cat "$log"
    ip netns delete "$ns"
    rm -rf "$dir"
done
exit 0
