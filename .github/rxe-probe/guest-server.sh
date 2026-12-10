#!/bin/sh
echo "rxe provider: $(md5sum /rt/usr/lib/x86_64-linux-gnu/libibverbs/librxe-rdmav59.so)"
# Server guest (10.0.0.2): chimera chrooted in /rt, RDMA listener on rxe0.
set -x
uname -r
ulimit -l unlimited
modprobe rdma_rxe; modprobe rdma_ucm
rdma link add rxe0 type rxe netdev eth0; echo "server rdma link add rc=$?"
ip -4 addr show eth0
mount --rbind /dev /rt/dev
mount -t proc proc /rt/proc
mount --rbind /sys /rt/sys
mkdir -p /rt/tmp && mount -t tmpfs tmpfs /rt/tmp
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

chroot /rt /bin/sh -c 'ulimit -l unlimited; exec env LD_LIBRARY_PATH=/usr/local/lib CHIMERA_NODE_ID=1 CHIMERA_INSTANCE=1 CHIMERA_GENERATION=1 /usr/local/sbin/chimera -d -c /tmp/chimera.json' > /tmp/chimera.log 2>&1 &
cpid=$!
sleep 5
rdma resource show cm_id
kill -0 $cpid && echo "SERVER_READY" || { echo "chimera exited"; cat /tmp/chimera.log; }
# Stay up until the container stops this guest; dump state periodically.
for i in $(seq 1 30); do
    sleep 10
    echo "--- server t=$((i*10))s ---"; rdma resource show cm_id; rdma resource show qp
    grep -i -E "rdma|rpc2|evpl|error|warn" /tmp/chimera.log | tail -15
done
grep -i -E "rdma|rpc2|evpl|error|warn" /tmp/chimera.log | tail -60
exit 0
