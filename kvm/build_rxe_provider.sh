#!/bin/bash
# SPDX-FileCopyrightText: 2026 Chimera-NAS Project Contributors
#
# SPDX-License-Identifier: Unlicense
#
# Usage: build_rxe_provider.sh <out_dir>
#
# Builds the Soft-RoCE (rxe) userspace provider from an rdma-core stable tag and
# leaves it in <out_dir>, under the same file name as the installed provider.
# kvm_nfs_rdma_kerberos_test_wrapper.sh puts it in place of the installed one in
# its server guest (CHIMERA_KVM_RXE_PROVIDER).
#
# Why: the rxe provider in rdma-core before 61.2 / 62.2 / 63.2 / 64.0 builds
# ibv_wr_* send requests with the wrong length.  wr_set_inline_data_list never
# adds up its buffers, so every inline send goes out empty, and wr_set_sge_list
# counts the first buffer once per buffer.  libevpl uses both, so a chimera
# server on Soft-RoCE answers every small call with an empty reply.  Ubuntu
# 26.04 ships 61.0.  Hardware providers are not affected.
#
# Run it in the dev container, so the provider matches the libibverbs chimera
# loads.  Needs network access (apt and github.com).

set -euo pipefail

OUT_DIR=$1
RDMA_CORE_TAG="${RDMA_CORE_TAG:-v61.2}"

stock=$(ls /usr/lib/*/libibverbs/librxe-rdmav*.so 2>/dev/null | head -1)
if [ -z "$stock" ]; then
    echo "no installed rxe provider (ibverbs-providers) to replace" >&2
    exit 1
fi

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq >&2
apt-get install -y -qq --no-install-recommends ca-certificates git build-essential \
    cmake ninja-build pkg-config libnl-3-dev libnl-route-3-dev libudev-dev python3 >/dev/null

src=$(mktemp -d)
trap 'rm -rf "$src"' EXIT
git clone -q --depth 1 --branch "$RDMA_CORE_TAG" https://github.com/linux-rdma/rdma-core.git "$src"
cmake -S "$src" -B "$src/build" -G Ninja -DNO_MAN_PAGES=1 -DNO_PYVERBS=1 >/dev/null
target=$(basename "$stock" .so)
ninja -C "$src/build" "${target#lib}" >&2

# The provider name carries libibverbs' private ABI version; one built for a
# different ABI would not load.
built="$src/build/lib/$(basename "$stock")"
if [ ! -f "$built" ]; then
    echo "rdma-core $RDMA_CORE_TAG did not build $(basename "$stock"):" >&2
    ls "$src/build/lib" >&2
    exit 1
fi

mkdir -p "$OUT_DIR"
cp -L "$built" "$OUT_DIR/"
echo "$OUT_DIR/$(basename "$stock")"
