#!/usr/bin/env bash
set -euo pipefail

source_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$source_dir"

output=${1:?Specify an output directory}
jobs=${JOBS:-$(nproc)}
source_commit=$(git rev-parse HEAD)
quarx_base=e4cc90e1253faecc5ff29d1187ae1808ea404f04
openwrt_base=ecd9120f0451920fd277c717fa06cc358d553409
base_kernel='6.18.60~e09e0ab8f31e117b6989f858bf366c8e-r1'
helper=package/utils/luci-app-be7000-wifi/root/usr/libexec/be7000-wifi
llvm_version=$(sed -n 's/^PKG_VERSION:=//p' tools/llvm-bpf/Makefile)

test "$source_commit" = "${GITHUB_SHA:-$source_commit}"
bash -n "$helper"
mkdir -p "$output"
output=$(cd "$output" && pwd)
printf 'r38468+140-%.10s\n' "$source_commit" > version

# The local build can use OpenWrt's source toolchain without an archive.
llvm_mode=source
llvm_sha=$(sed -n 's/^PKG_HASH:=//p' tools/llvm-bpf/Makefile)
if [[ -n "${LLVM_BPF_ARCHIVE:-}" ]]; then
    printf '%s  %s\n' "${BE7000_BPF_SHA256:?Missing prebuilt compiler checksum}" "$LLVM_BPF_ARCHIVE" | sha256sum -c
    tar --zstd -xf "$LLVM_BPF_ARCHIVE"
    test "$(cat llvm-bpf/.llvm-version)" = "$llvm_version"
    llvm-bpf/bin/clang --target=bpf -x c -c /dev/null -o /dev/null
    llvm_mode=prebuilt
    llvm_sha=$BE7000_BPF_SHA256
fi

cp lab/be7000/feeds.pinned feeds.conf
./scripts/feeds update -a
install -m 0644 lab/be7000/902-pf-ring-bind-sockaddr-unsized.patch \
    feeds/packages/libs/libpfring/patches/
./scripts/feeds install -a
bash package/utils/luci-app-be7000-wifi/prepare-luci.sh .
cp config.be7000-nand .config
if [[ -n "${BE7000_CCACHE_DIR:-}" ]]; then
    printf '\nCONFIG_CCACHE=y\nCONFIG_CCACHE_DIR="%s"\n' "$BE7000_CCACHE_DIR" >> .config
fi
make defconfig
grep -Fx 'CONFIG_TARGET_qualcommbe_ipq95xx_DEVICE_xiaomi_be7000-nand=y' .config
if [[ "$llvm_mode" == prebuilt ]]; then
    grep -Fx 'CONFIG_USE_LLVM_PREBUILT=y' .config
else
    grep -Fx 'CONFIG_USE_LLVM_BUILD=y' .config
fi

make download -j"$jobs"
make -j"$jobs" V=s

# Verify the complete prepared source used by this build; a string in a KO
# is insufficient to establish an advertised hardware capability.
prepared_mac=$(find build_dir -path '*/backports-7.2/drivers/net/wireless/ath/ath12k/mac.c' -type f -print -quit)
test -n "$prepared_mac"
printf '%s  %s\n' 37de0dedfbc816e29297ca3b4583109b57fa27dbf45e8a700ddcbecaa91e5b7f "$prepared_mac" | sha256sum -c
test "$(grep -Fc 'ieee80211_hw_set(hw, SUPPORTS_TX_ENCAP_OFFLOAD);' "$prepared_mac")" = 1
test "$(grep -Fc 'ieee80211_hw_set(hw, SUPPORTS_RX_DECAP_OFFLOAD);' "$prepared_mac" || true)" = 0

installed_helper=$(find build_dir -path '*/root-qualcommbe/usr/libexec/be7000-wifi' -type f -print -quit)
test -n "$installed_helper"
cmp "$helper" "$installed_helper"

nand_marker=$(find build_dir -path "*/root/etc/be7000-nand-layout" -type f -print -quit)
test -n "$nand_marker"
nand_root=$(dirname "$(dirname "$nand_marker")")
test "$(cat "$nand_root/etc/modules.d/qcom-ppe-offload")" = "qcom-ppe tx_bql=1"
test -s "$nand_root/lib/modules/6.18.60/ath12k.ko"
grep -aFq 'failed to set congestion control MAX MSDUS' "$nand_root/lib/modules/6.18.60/ath12k.ko"
# Both modules must carry the reviewed AQL descriptor ownership interface.
test -s "$nand_root/lib/modules/6.18.60/ath12k_wifi7.ko"
grep -aFq 'ath12k_dp_tx_complete_txbuf' "$nand_root/lib/modules/6.18.60/ath12k.ko"
grep -aFq 'ath12k_dp_tx_complete_txbuf' "$nand_root/lib/modules/6.18.60/ath12k_wifi7.ko"

images=bin/targets/qualcommbe/ipq95xx
test -s "$images/packages/kernel-$base_kernel.apk"
sysupgrade=$(find "$images" -maxdepth 1 -name '*-xiaomi_be7000-nand-squashfs-sysupgrade.bin')
factory=$(find "$images" -maxdepth 1 -name '*-xiaomi_be7000-nand-squashfs-factory.ubi')
test -s "$sysupgrade"
test -s "$factory"
fwtool=staging_dir/host/bin/fwtool
"$fwtool" -q -i "$output/sysupgrade-metadata.json" "$sysupgrade"
jq -e '.supported_devices | index("xiaomi,be7000-nand")' "$output/sysupgrade-metadata.json"
install -m 0644 "$sysupgrade" "$factory" "$output/"
find "$images" -maxdepth 1 -name '*-xiaomi_be7000-nand-*.manifest' -exec cp '{}' "$output/" ';'
cp .config "$output/config.buildinfo"
cp version lab/be7000/feeds.pinned "$output/"
printf '%s\n' "$source_commit" > "$output/source-commit.txt"
cat > "$output/diagnostic-control.txt" <<EOF
experiment=RX_NATIVE_ONLY
production_fix=false
source=$source_commit
base=493c5a6249bac543a88cecd7301738f859a31655
version=140
patch116_sha256=6cd3bd61a2fe23a7017d13720e948b57646fb4acc4a0bcf47ce1ffa875afbd45
prepared_mac_sha256=37de0dedfbc816e29297ca3b4583109b57fa27dbf45e8a700ddcbecaa91e5b7f
expected_rx_decap_capability=absent
expected_tx_encap_capability=present
aql=retained
bql=Y
firmware_readback=not_available
EOF
printf '%s\n' "$quarx_base" > "$output/quarx-base-commit.txt"
printf '%s\n' "$openwrt_base" > "$output/openwrt-base-commit.txt"
printf '%s\n' "$base_kernel" > "$output/kernel-abi.txt"
printf 'mode=%s\nversion=%s\nsha256=%s\n' "$llvm_mode" "$llvm_version" "$llvm_sha" > "$output/llvm-bpf.txt"
(
    cd "$output"
    sha256sum -- *.bin *.ubi > SHA256SUMS
)
