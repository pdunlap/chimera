#!/bin/sh
# Runs inside the KVM guest (passed base64-encoded as test_cmd).
set -x
uname -a
cat /etc/os-release | head -3
ip -4 addr show eth0
find /lib/modules/$(uname -r) -name 'rdma_rxe*'
modprobe rdma_rxe; echo "guest modprobe rc=$?"
lsmod | grep -E 'rxe|ib_core'
command -v rdma rping ibv_devinfo
rdma link add rxe0 type rxe netdev eth0; echo "guest rdma link add rc=$?"
rdma link show
ls -l /dev/infiniband
find /lib/modules/$(uname -r) -name "rpcrdma*"
modprobe rpcrdma; echo "guest modprobe rpcrdma rc=$?"
lsmod | grep rpcrdma
if command -v rping >/dev/null; then
    ulimit -l unlimited
    timeout 30 rping -c -a 10.0.0.1 -p 7471 -C 3 -v; echo "guest rping rc=$?"
else
    echo "guest has no rping"
fi
exit 0
