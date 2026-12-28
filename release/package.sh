#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Makes the two release archives. Only Wattstone's own files go in: nothing
# from hw/rtl/ip, and no U-Boot (GPL-2.0; build it with sw/firmware/uboot).
#   release/package.sh <version> <output directory>
# The JavaScript archive needs web/dist, built by web/build.sh.
set -eu
version=${1:?version} out=$(mkdir -p "${2:?output directory}" && cd "$2" && pwd)
cd "$(dirname "$0")/.."
[ -f web/dist/blobs.js ] || { echo "run web/build.sh first" >&2; exit 1; }
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT

rtl=$stage/wattstone-rtl-$version
git ls-files hw/rtl/cpu/wattcore\* hw/rtl/gpu hw/rtl/soc hw/rtl/interconnect hw/rtl/slc \
    hw/rtl/wattstone_uncore.sv hw/sim hw/synth/synth.sh hw/pd sw/firmware sw/boot_test sw/bench sw/ai \
    sw/linux/arch/riscv/boot/dts web/wattstone.js web/fpu.js docs/TESTING.md LICENSE NOTICE |
while read -r f; do
    case $f in *.pyc) continue;; esac
    mkdir -p "$rtl/$(dirname "$f")" && cp "$f" "$rtl/$f"
done
cp release/MANUFACTURING.md "$rtl/"

js=$stage/wattstone-js-$version
mkdir -p "$js/dist" "$js/test"
cp web/index.html web/*.js web/README.md LICENSE NOTICE "$js/"
cp web/test/boot.js web/test/isa.js "$js/test/"
cp web/dist/blobs.js web/dist/firmware.bin web/dist/payload.bin web/dist/opensbi.bin web/dist/OPENSBI-LICENSE.txt "$js/dist/"
cp release/JS-README.txt "$js/START-HERE.txt"

for name in wattstone-rtl-$version wattstone-js-$version; do
    rm -f "$out/$name.zip"
    (cd "$stage" && zip -qrX "$out/$name.zip" "$name")
done
(cd "$out" && sha256sum wattstone-rtl-$version.zip wattstone-js-$version.zip > SHA256SUMS.txt)
