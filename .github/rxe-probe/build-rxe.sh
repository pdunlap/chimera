#!/bin/bash
# Build the rdma-core rxe provider at a fixed stable tag (both ibv_wr_* fixes:
# wr_set_inline_data_list length, wr_set_sge_list length) and copy it to $1.
set -euxo pipefail
out=$1
tag=v61.2
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends ca-certificates git build-essential \
    cmake ninja-build pkg-config libnl-3-dev libnl-route-3-dev libudev-dev python3 >/dev/null
git clone -q --depth 1 --branch "$tag" https://github.com/linux-rdma/rdma-core.git /src
cd /src
mkdir build && cd build
cmake -GNinja -DNO_MAN_PAGES=1 -DNO_PYVERBS=1 -DENABLE_RESOLVE_NEIGH=0 .. >/dev/null
ninja rxe-rdmav59
lib=$(ls lib/librxe-rdmav*.so)
ls -l lib/librxe*
strings "$lib" | grep -m3 IBVERBS_PRIVATE || true
cp -L "$lib" "$out/"
