#!/bin/sh
# Client guest (10.0.0.3): mounts the server guest over TCP, then RDMA.
set -x
uname -r
ulimit -l unlimited
modprobe rdma_rxe; modprobe rpcrdma
rdma link add rxe0 type rxe netdev eth0; echo "client rdma link add rc=$?"
ip -4 addr show eth0
for i in $(seq 1 60); do
    if bash -c 'echo > /dev/tcp/10.0.0.2/2049' 2>/dev/null; then echo "server up after ${i}s"; break; fi
    sleep 1
done
sleep 3
T=/sys/kernel/tracing
mountpoint -q $T || mount -t tracefs nodev $T
echo 8192 > $T/buffer_size_kb
echo 1 > $T/events/rpcrdma/enable; echo "rpcrdma trace rc=$?"
echo 1 > $T/events/sunrpc/enable
check() {
    label=$1; shift
    mkdir -p /mnt/t
    timeout 40 mount -t nfs -o "$@" 10.0.0.2:/share /mnt/t & mp=$!
    sleep 10
    echo "--- client during mount $label ---"; rdma resource show cm_id; rdma resource show qp
    dmesg | grep -i -E 'rpcrdma|xprtrdma' | tail -10
    wait $mp; rc=$?
    echo "mount $label rc=$rc"
    echo "--- trace $label (rpcrdma + sunrpc) ---"
    grep -v -E 'svc_|cache_' $T/trace | tail -150
    echo > $T/trace
    if [ $rc -eq 0 ]; then
        grep /mnt/t /proc/mounts
        dd if=/dev/urandom of=/tmp/src bs=1M count=8 2>/dev/null
        cp /tmp/src /mnt/t/f_$label && sync
        echo 3 > /proc/sys/vm/drop_caches
        cmp /tmp/src /mnt/t/f_$label; echo "readback $label rc=$?"
        umount /mnt/t; echo "umount $label rc=$?"
    fi
}
check tcp_v3 vers=3,proto=tcp,nolock
echo > $T/trace
check rdma_v3 vers=3,proto=rdma,port=20049,nolock,mountport=20048,mountproto=tcp
check rdma_v41 vers=4.1,proto=rdma,port=20049
rdma statistic show link rxe0/1 | head -5
exit 0
