#!/bin/bash
# SPDX-FileCopyrightText: 2026 Chimera-NAS Project Contributors
#
# SPDX-License-Identifier: Unlicense
#
# Usage: kvm_nfs_rdma_kerberos_test_wrapper.sh <vmlinuz> <rootfs.qcow2> \
#                                              <chimera_binary> <nfsver>
#
# Mounts a chimera export over NFS-over-RDMA from a real Linux client that has
# a machine keytab and rpc.gssd, on Soft-RoCE (rdma_rxe).
#
#   MOUNT_SEC        krb5 (default), krb5i, krb5p or sys
#   NFS_EXPECT_DENY  set: the mount must fail with permission denied
#                    unset: the mount must succeed, over RDMA, and a file
#                    written through it must read back identical
#
# Soft-RoCE carries traffic only in the kernel's initial network namespace, so
# chimera cannot run in a netns in this container as the TCP Kerberos test does.
# Two guests share a bridge in a netns instead:
#
#   10.0.0.1  bridge: the MIT KDC (realm TEST.LOCAL)
#   10.0.0.2  server guest: chimera, run from this container's filesystem
#             (9p, read-only, chroot), with an rxe device on its eth0
#   10.0.0.3  client guest: krb5.conf + machine keytab + rpc.gssd, an rxe
#             device on its eth0, and the mount
#
# The server guest uses the rxe provider named by CHIMERA_RXE_PROVIDER in place
# of the installed one (see build_rxe_provider.sh: the one Ubuntu 26.04 ships
# sends empty replies).  Set CHIMERA_RXE_STOCK_OK=1 instead once the installed
# provider carries the fixes.
#
# Skips (exit 77) without a working provider, /dev/kvm or the krb5 tooling.
# With CHIMERA_REQUIRE_RDMA=1 each of those fails (exit 1) instead, so an RDMA
# lane cannot pass by skipping.

set -u

source "$(dirname "${BASH_SOURCE[0]}")/../scripts/chimera_clientid_test_env.sh"

log() { echo "[kvm_rdma_krb] $*" >&2; }

# A missing prerequisite skips the test, unless the lane requires RDMA.
skip() {
    if [ "${CHIMERA_REQUIRE_RDMA:-0}" = 1 ]; then
        log "FAIL (CHIMERA_REQUIRE_RDMA=1): $*"
        exit 1
    fi
    log "SKIP: $*"
    exit 77
}

[ "$(uname -m)" = "x86_64" ] || skip "x86_64 only"
QEMU_BIN="qemu-system-x86_64"
QEMU_MACHINE="-M microvm,acpi=on,rtc=on,pit=on,pcie=on"

# Backstop for each guest; see kvm_nfs_kerberos_test_wrapper.sh.
KVM_QEMU_DEADLINE="${KVM_QEMU_DEADLINE:-2400}"

VMLINUZ=$1
ROOTFS=$2
CHIMERA_BINARY=$3
NFS_VERSION=$4
MOUNT_SEC="${MOUNT_SEC:-krb5}"

REALM="TEST.LOCAL"
KDC_IP="10.0.0.1"
KDC_PORT="8899"
SERVER_IP="10.0.0.2"
CLIENT_IP="10.0.0.3"
SERVER_HOST="nfsserver.test.local"
CLIENT_HOST="nfsclient.test.local"
RDMA_PORT=20049

TEST_ID="$$_$(date +%s%N | tail -c 6)"
NETNS_NAME="kvm_rkrb_${TEST_ID}"
BRIDGE="br0"
TAP_SERVER="taprs_$$"
TAP_CLIENT="taprc_$$"
BUILD_DIR=$(dirname "$(dirname "$CHIMERA_BINARY")")
SESSION_DIR=$(mktemp -d "${BUILD_DIR}/kvm_rkrb_session_XXXXXX")
KRB_DIR="${SESSION_DIR}/krb"
CLIENT_SHARE="${SESSION_DIR}/client"
SERVER_KEYTAB="${SESSION_DIR}/server.keytab"
CONFIG_FILE="${SESSION_DIR}/chimera.json"
SERVER_LOG=$(mktemp /tmp/kvm_rkrb_server_XXXXXX.log)
CLIENT_LOG=$(mktemp /tmp/kvm_rkrb_client_XXXXXX.log)

cleanup() {
    echo "=== Server guest serial log ==="
    cat "$SERVER_LOG" 2>/dev/null
    echo "=== Client guest serial log ==="
    cat "$CLIENT_LOG" 2>/dev/null
    if ip netns list 2>/dev/null | grep -q "^${NETNS_NAME}"; then
        ip netns pids "${NETNS_NAME}" 2>/dev/null | xargs -r kill -9 2>/dev/null || true
        sleep 0.1
        ip netns delete "${NETNS_NAME}" 2>/dev/null || true
    fi
    rm -f "$SERVER_LOG" "$CLIENT_LOG"
    rm -rf "$SESSION_DIR"
    # Reclaim both guests (and their timeout(1) parents) by walking this shell's
    # own process tree; see kvm_nfs_kerberos_test_wrapper.sh.
    kvm_tree=""
    kvm_frontier="$(pgrep -P $$ 2>/dev/null)"
    while [ -n "${kvm_frontier}" ]; do
        kvm_tree="${kvm_tree} ${kvm_frontier}"
        kvm_next=""
        for kvm_p in ${kvm_frontier}; do
            kvm_next="${kvm_next} $(pgrep -P "${kvm_p}" 2>/dev/null)"
        done
        kvm_frontier="${kvm_next}"
    done
    for kvm_p in ${kvm_tree}; do
        kill -TERM "${kvm_p}" 2>/dev/null || true
    done
}
trap cleanup EXIT

check_requirements() {
    [ -e /dev/kvm ] || skip "/dev/kvm not available"
    local cmd
    for cmd in kdb5_util krb5kdc kadmin.local; do
        command -v "$cmd" &>/dev/null || skip "missing $cmd"
    done
    PROVIDER=""
    STOCK_PROVIDER=""
    if [ -n "${CHIMERA_RXE_PROVIDER:-}" ]; then
        [ -r "${CHIMERA_RXE_PROVIDER}" ] ||
            skip "CHIMERA_RXE_PROVIDER=${CHIMERA_RXE_PROVIDER} is not readable"
        STOCK_PROVIDER=$(ls /usr/lib/*/libibverbs/"$(basename "${CHIMERA_RXE_PROVIDER}")" 2>/dev/null | head -1)
        if [ -z "$STOCK_PROVIDER" ]; then
            log "$(basename "${CHIMERA_RXE_PROVIDER}") is not the installed rxe provider's name"
            exit 1
        fi
        # The server guest reads both through its view of this container's root.
        PROVIDER=$(readlink -f "${CHIMERA_RXE_PROVIDER}")
    elif [ "${CHIMERA_RXE_STOCK_OK:-0}" != 1 ]; then
        skip "no patched soft-RoCE provider (set CHIMERA_RXE_PROVIDER, see kvm/build_rxe_provider.sh, or CHIMERA_RXE_STOCK_OK=1 if the stock one is fixed)"
    fi
}

setup_kdc() {
    mkdir -p "${KRB_DIR}/db" "${CLIENT_SHARE}"

    cat > "${KRB_DIR}/kdc.conf" <<EOF
[kdcdefaults]
    kdc_ports = ${KDC_PORT}
    kdc_tcp_ports = ${KDC_PORT}

[realms]
    ${REALM} = {
        database_name = ${KRB_DIR}/db/principal
        admin_keytab = ${KRB_DIR}/db/kadm5.keytab
        acl_file = ${KRB_DIR}/db/kadm5.acl
        key_stash_file = ${KRB_DIR}/db/.k5.${REALM}
        kdc_ports = ${KDC_PORT}
        max_life = 24h
        max_renewable_life = 7d
    }
EOF

    cat > "${KRB_DIR}/krb5.conf" <<EOF
[libdefaults]
    default_realm = ${REALM}
    dns_lookup_realm = false
    dns_lookup_kdc = false
    dns_canonicalize_hostname = false
    rdns = false
    ticket_lifetime = 24h
    forwardable = true

[realms]
    ${REALM} = {
        kdc = ${KDC_IP}:${KDC_PORT}
        admin_server = ${KDC_IP}:${KDC_PORT}
    }

[domain_realm]
    .test.local = ${REALM}
    test.local = ${REALM}
EOF

    echo "*/admin@${REALM} *" > "${KRB_DIR}/db/kadm5.acl"

    export KRB5_CONFIG="${KRB_DIR}/krb5.conf"
    export KRB5_KDC_PROFILE="${KRB_DIR}/kdc.conf"

    kdb5_util create -s -r "${REALM}" -P "$(head -c 32 /dev/urandom | base64)" 2>/dev/null

    # nfs/<server> -> chimera's acceptor keytab; host/<client> -> the client's
    # machine keytab, which rpc.gssd uses for the mount and, under NFSv4.1, for
    # the client's state-management calls.
    kadmin.local -q "addprinc -randkey nfs/${SERVER_HOST}@${REALM}" 2>/dev/null
    kadmin.local -q "addprinc -randkey host/${CLIENT_HOST}@${REALM}" 2>/dev/null
    kadmin.local -q "ktadd -k ${SERVER_KEYTAB} nfs/${SERVER_HOST}@${REALM}" 2>/dev/null
    kadmin.local -q "ktadd -k ${CLIENT_SHARE}/krb5.keytab host/${CLIENT_HOST}@${REALM}" 2>/dev/null

    cp "${KRB_DIR}/krb5.conf" "${CLIENT_SHARE}/krb5.conf"
    cat > "${CLIENT_SHARE}/hosts" <<EOF
${SERVER_IP} ${SERVER_HOST}
${CLIENT_IP} ${CLIENT_HOST}
EOF
    # The server guest runs chimera as root, but reads these over 9p as this
    # container's files: keep them world-readable.
    chmod -R a+rX "${SESSION_DIR}"
}

generate_config() {
    cat > "$CONFIG_FILE" <<EOF
{
    "common": { "rcu_reclaim_threads": 4 },
    "server": {
        "threads": 2,
        "protocols": {
            "nfs": {
                "enabled": true,
                "rdma": true,
                "rdma_hostname": "${SERVER_IP}",
                "rdma_port": ${RDMA_PORT},
                "auth": { "kerberos_enabled": true, "kerberos_keytab": "${SERVER_KEYTAB}" },
                "versions": {
                    "3": { "external_portmap": false }
                }
            }
        }
    },
    "filesystems": { "fs0": { "module": "memfs" } },
    "mounts": { "share": { "module": "memfs", "path": "fs0" } },
    "exports": { "/share": { "path": "/share" } }
}
EOF
}

# Server guest: an rxe device on eth0, this container's root at /rt (read-only)
# with the fixed provider bound over the installed one, chimera chrooted there.
# Only /tmp and /run are writable, so the Kerberos replay cache goes to /tmp.
generate_server_script() {
    chimera_clientid_test_env   # a fresh supervisor grant per start
    cat > "${SESSION_DIR}/server.sh" <<EOF
#!/bin/bash
set -x
ulimit -l unlimited
modprobe rdma_rxe && modprobe rdma_ucm || { echo "RXE_MODULES_MISSING"; exit 1; }
rdma link add rxe0 type rxe netdev eth0 || { echo "RXE_LINK_FAILED"; exit 1; }
EOF
    if [ -n "${PROVIDER}" ]; then
        # The provider first: it may live under /tmp, which gets a tmpfs below.
        cat >> "${SESSION_DIR}/server.sh" <<EOF
mount --bind /rt${PROVIDER} /rt${STOCK_PROVIDER} || { echo "RXE_PROVIDER_BIND_FAILED"; exit 1; }
md5sum /rt${PROVIDER} /rt${STOCK_PROVIDER}
EOF
    fi
    cat >> "${SESSION_DIR}/server.sh" <<EOF
mount --rbind /dev /rt/dev
mount -t proc proc /rt/proc
mount --rbind /sys /rt/sys
mount -t tmpfs tmpfs /rt/tmp
mount -t tmpfs tmpfs /rt/run
exec chroot /rt env \\
    KRB5_CONFIG=${KRB_DIR}/krb5.conf KRB5_KTNAME=${SERVER_KEYTAB} KRB5RCACHEDIR=/tmp \\
    CHIMERA_NODE_ID=${CHIMERA_NODE_ID} CHIMERA_INSTANCE=${CHIMERA_INSTANCE} \\
    CHIMERA_GENERATION=${CHIMERA_GENERATION} \\
    ${CHIMERA_BINARY} -c ${CONFIG_FILE}
EOF
}

# Client guest: krb5 material from the 9p share, rpc.gssd, an rxe device, then
# the mount.  Everything the test decides runs here; its exit code is the
# test's.
generate_client_script() {
    local opts="vers=${NFS_VERSION},proto=rdma,port=${RDMA_PORT},sec=${MOUNT_SEC}"
    case "${NFS_VERSION}" in
        # The MOUNT protocol has no RDMA binding: reach mountd over TCP.  No
        # rpc.statd in the image, so no NLM.
        3*) opts="${opts},nolock,mountproto=tcp,mountport=20048" ;;
    esac

    cat > "${CLIENT_SHARE}/client.sh" <<EOF
#!/bin/bash
set -x
ulimit -l unlimited
hostname ${CLIENT_HOST}
cp /mnt/s/krb5.conf /etc/krb5.conf
cp /mnt/s/krb5.keytab /etc/krb5.keytab
cat /mnt/s/hosts >> /etc/hosts
mkdir -p /run/rpc_pipefs
mountpoint -q /run/rpc_pipefs || mount -t rpc_pipefs rpc_pipefs /run/rpc_pipefs
pkill -x rpc.gssd
/usr/sbin/rpc.gssd
modprobe rdma_rxe && modprobe rpcrdma || { echo "RXE_MODULES_MISSING"; exit 1; }
rdma link add rxe0 type rxe netdev eth0 || { echo "RXE_LINK_FAILED"; exit 1; }
for i in \$(seq 1 180); do
    (echo > /dev/tcp/${SERVER_IP}/2049) 2>/dev/null && break
    sleep 1
done
sleep 1
mkdir -p /mnt/t
EOF

    if [ -n "${NFS_EXPECT_DENY:-}" ]; then
        # A refusal proves nothing if Kerberos fails altogether: first a
        # sec=krb5 mount on the same setup has to work.
        cat >> "${CLIENT_SHARE}/client.sh" <<EOF
timeout 120 mount -t nfs -o ${opts/sec=${MOUNT_SEC}/sec=krb5} ${SERVER_HOST}:/share /mnt/t || { echo "RDMA_KRB_DENY_PRECHECK_FAILED"; exit 1; }
umount /mnt/t || { echo "RDMA_KRB_DENY_PRECHECK_UMOUNT_FAILED"; exit 1; }
EOF
    fi

    cat >> "${CLIENT_SHARE}/client.sh" <<EOF
timeout 120 mount -t nfs -o ${opts} ${SERVER_HOST}:/share /mnt/t 2>/tmp/mnterr
rc=\$?
cat /tmp/mnterr
echo "mount rc=\$rc"
EOF

    if [ -n "${NFS_EXPECT_DENY:-}" ]; then
        # A refusal has to arrive as permission denied, promptly: not a hang
        # (timeout's 124), not a mount, not some other error.
        cat >> "${CLIENT_SHARE}/client.sh" <<'EOF'
if [ $rc -eq 0 ]; then echo "RDMA_KRB_DENY_FAILED_MOUNTED"; umount /mnt/t; exit 1; fi
if [ $rc -eq 124 ]; then echo "RDMA_KRB_DENY_FAILED_HUNG"; exit 1; fi
if grep -qiE 'denied|not permitted|permission' /tmp/mnterr; then echo "RDMA_KRB_DENY_OK"; exit 0; fi
echo "RDMA_KRB_DENY_WRONG_ERROR"
exit 1
EOF
    else
        cat >> "${CLIENT_SHARE}/client.sh" <<'EOF'
[ $rc -eq 0 ] || { echo "RDMA_KRB_MOUNT_FAILED"; exit 1; }
grep ' /mnt/t ' /proc/mounts
grep ' /mnt/t ' /proc/mounts | grep -q 'proto=rdma' || { echo "RDMA_KRB_NOT_RDMA"; exit 1; }
dd if=/dev/urandom of=/tmp/src bs=1M count=8 2>/dev/null
cp /tmp/src /mnt/t/f && sync || { echo "RDMA_KRB_WRITE_FAILED"; exit 1; }
echo 3 > /proc/sys/vm/drop_caches
cmp /tmp/src /mnt/t/f || { echo "RDMA_KRB_READBACK_DIFFERS"; exit 1; }
rm /mnt/t/f
umount /mnt/t || { echo "RDMA_KRB_UMOUNT_FAILED"; exit 1; }
echo "RDMA_KRB_RW_OK"
exit 0
EOF
    fi
}

# Mount a 9p share in the guest, retrying: under ctest the 9p device can race
# the guest's first probe (see kvm_nfs_kerberos_test_wrapper.sh).
mount_9p_cmd() {   # tag dir extra_opts
    echo "modprobe 9pnet_virtio; modprobe 9p; mkdir -p $2; for i in 1 2 3 4 5 6 7 8 9 10; do mount -t 9p -o trans=virtio,version=9p2000.L,msize=512000${3:-} $1 $2 && break; sleep 1; done"
}

run_guest() {   # tap ip mac log cmd [qemu args...]
    local tap=$1 ip=$2 mac=$3 log_file=$4 cmd=$5
    shift 5
    ip netns exec "${NETNS_NAME}" timeout --foreground --kill-after=10s "${KVM_QEMU_DEADLINE}" "$QEMU_BIN" \
        -enable-kvm -smp 2 -m "${GUEST_MEM}" -cpu host \
        -kernel "$VMLINUZ" \
        $QEMU_MACHINE \
        -nodefaults \
        -drive file="$ROOTFS",if=virtio,format=qcow2,snapshot=on \
        -netdev tap,id=net0,ifname="${tap}",script=no,downscript=no \
        -device virtio-net-pci,netdev=net0,romfile="",mac="${mac}" \
        "$@" \
        -serial file:"${log_file}" \
        -nographic \
        -no-reboot \
        -append "root=/dev/vda rw console=ttyS0 net.ifnames=0 biosdevname=0 quiet mitigations=off tsc=reliable panic=-1 guest_ip=${ip} test_cmd=\"${cmd}\" init=/init.sh" \
        </dev/null
}

check_requirements
setup_kdc
generate_config
generate_server_script
generate_client_script
chmod -R a+rX "${SESSION_DIR}"

# netns + bridge, one TAP per guest
ip netns add "${NETNS_NAME}"
ip netns exec "${NETNS_NAME}" ip link set lo up
ip netns exec "${NETNS_NAME}" ip link add "${BRIDGE}" type bridge
ip netns exec "${NETNS_NAME}" ip link set "${BRIDGE}" type bridge stp_state 0 forward_delay 0
ip netns exec "${NETNS_NAME}" ip addr add "${KDC_IP}/24" dev "${BRIDGE}"
ip netns exec "${NETNS_NAME}" ip link set "${BRIDGE}" up
for tap in "${TAP_SERVER}" "${TAP_CLIENT}"; do
    ip netns exec "${NETNS_NAME}" ip tuntap add dev "${tap}" mode tap
    ip netns exec "${NETNS_NAME}" ip link set "${tap}" master "${BRIDGE}"
    ip netns exec "${NETNS_NAME}" ip link set "${tap}" up
done

# KDC on the bridge address
ip netns exec "${NETNS_NAME}" env \
    KRB5_CONFIG="${KRB_DIR}/krb5.conf" KRB5_KDC_PROFILE="${KRB_DIR}/kdc.conf" \
    krb5kdc -n -P "${SESSION_DIR}/kdc.pid" &
for _ in $(seq 1 60); do
    [ -f "${SESSION_DIR}/kdc.pid" ] && kill -0 "$(cat "${SESSION_DIR}/kdc.pid" 2>/dev/null)" 2>/dev/null && break
    sleep 0.5
done

# Server guest, in the background.  Its root view is read-only; multidevs=remap
# keeps inode numbers unique across the container's several mounts.
GUEST_MEM=2G run_guest "${TAP_SERVER}" "${SERVER_IP}" 52:54:00:00:00:02 "${SERVER_LOG}" \
    "$(mount_9p_cmd hostroot /rt ,cache=loose) && bash /rt${SESSION_DIR}/server.sh" \
    -fsdev local,id=rootfs9p,path=/,security_model=none,readonly=on,multidevs=remap \
    -device virtio-9p-pci,fsdev=rootfs9p,mount_tag=hostroot &
SERVER_GUEST_PID=$!

# Wait for chimera's NFS port.  Until the guest's eth0 is up a connect waits
# out ARP, so bound each try and the whole wait by time, not by count.
server_up=""
wait_start=$SECONDS
while [ $((SECONDS - wait_start)) -lt "${KVM_RDMA_SERVER_WAIT:-240}" ]; do
    if ! kill -0 "${SERVER_GUEST_PID}" 2>/dev/null; then
        log "server guest exited before chimera came up"
        exit 1
    fi
    if ip netns exec "${NETNS_NAME}" timeout 2 bash -c "echo > /dev/tcp/${SERVER_IP}/2049" 2>/dev/null; then
        server_up=1
        break
    fi
    sleep 1
done
if [ -z "$server_up" ]; then
    log "chimera in the server guest did not come up"
    exit 1
fi
log "chimera up in the server guest after $((SECONDS - wait_start))s"

# Client guest, in the foreground; its exit code is the test's.
GUEST_MEM=1G run_guest "${TAP_CLIENT}" "${CLIENT_IP}" 52:54:00:00:00:03 "${CLIENT_LOG}" \
    "$(mount_9p_cmd clientshare /mnt/s) && bash /mnt/s/client.sh" \
    -fsdev local,id=client9p,path="${CLIENT_SHARE}",security_model=none,readonly=on \
    -device virtio-9p-pci,fsdev=client9p,mount_tag=clientshare

EXIT_CODE=$(grep -oP 'CHIMERA_KVM_EXIT_CODE=\K[0-9]+' "$CLIENT_LOG" | tail -1)
exit "${EXIT_CODE:-1}"
