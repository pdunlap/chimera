#!/bin/sh
# Runs inside the KVM guest from the payload disk (/rt = the chimera runtime
# image's filesystem).  chimera runs chrooted in /rt on the guest kernel, in
# the guest's init_net, and the guest mounts it over TCP, then over RDMA.
set -x
uname -r
ulimit -l unlimited
modprobe rdma_rxe; modprobe rdma_ucm; modprobe rpcrdma
rdma link add rxe0 type rxe netdev eth0; echo "guest rdma link add rc=$?"
rdma link show

mount --rbind /dev /rt/dev
mount -t proc proc /rt/proc
mount --rbind /sys /rt/sys
mkdir -p /rt/tmp && mount -t tmpfs tmpfs /rt/tmp
ls /rt/dev/infiniband

cat > /rt/tmp/chimera.json <<'EOF'
{
    "server": {
        "threads": 2,
        "protocols": {
            "nfs": {
                "enabled": true,
                "rdma": true,
                "rdma_hostname": "10.0.0.2",
                "rdma_port": 20049,
                "versions": { "3": { "external_portmap": false } }
            }
        }
    },
    "filesystems": { "fs0": { "module": "memfs" } },
    "mounts": { "share": { "module": "memfs", "path": "fs0" } },
    "exports": { "/share": { "path": "/share" } }
}
EOF

chroot /rt env LD_LIBRARY_PATH=/usr/local/lib /usr/local/sbin/chimera -v; echo "chimera -v rc=$?"
chroot /rt /bin/sh -c 'ulimit -l unlimited; exec env LD_LIBRARY_PATH=/usr/local/lib CHIMERA_NODE_ID=1 CHIMERA_INSTANCE=1 CHIMERA_GENERATION=1 /usr/local/sbin/chimera -d -c /tmp/chimera.json' > /tmp/chimera.log 2>&1 &
cpid=$!
for i in $(seq 1 30); do
    if ss -ltn | grep -q ':2049 '; then break; fi
    sleep 1
done
ss -ltnp
echo "--- RDMA CM ids after start ---"; rdma resource show cm_id
grep -i -E "rdma|20049|rxe|verbs|device" /tmp/chimera.log | head -40
kill -0 $cpid && echo "chimera running" || { echo "chimera exited"; cat /tmp/chimera.log; exit 0; }

check() {
    label=$1; shift
    mkdir -p /mnt/t
    timeout 40 mount -t nfs -o "$@" 10.0.0.2:/share /mnt/t & mp=$!
    sleep 10
    echo "--- during mount $label ---"; rdma resource show cm_id; rdma resource show qp
    dmesg | grep -i -E 'rpcrdma|xprtrdma|rdma' | tail -15
    wait $mp; rc=$?
    echo "mount $label rc=$rc"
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
check tcp_v41 vers=4.1,proto=tcp
check rdma_v3 vers=3,proto=rdma,port=20049,nolock
check rdma_v41 vers=4.1,proto=rdma,port=20049
rdma statistic show link rxe0/1 2>/dev/null | head -5
echo "--- chimera log (rdma/evpl lines) ---"
grep -i -E "rdma|rpc2|evpl|error|warn" /tmp/chimera.log | tail -80
kill $cpid
exit 0
