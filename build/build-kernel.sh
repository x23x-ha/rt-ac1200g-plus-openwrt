#!/bin/bash
# The OpenWrt (OWRT_VERSION, default 25.12.7) bcm53xx kernel with patches/kernel/* (bgmac: 64-byte TX
# DMA bursts). Without it the BCM53573's gmac corrupts forwarded frames: UDP
# checksum errors and truncated packets on the receiver, mostly for Wi-Fi uploads
# through the router, but wired forwarding too. Open source; the result works
# for both the b43 and the wl image.
#
#   build/build-kernel.sh       -> build/out-kernel/zImage   (1-2 h the first time)
#   ZIMAGE=build/out-kernel/zImage HT=1 build/make-image.sh
#   FASTPATH=1 build/build-kernel.sh -> build/out-kernel-fastpath/{zImage,fastpath.ko}
#     NAT fast path from the TP-Link Archer C1200 v2 port: patches/kernel-fastpath/*
#     (323 bgmac RX hook, includes the 64-byte TX bursts; 324 RX headroom) instead
#     of patches/kernel/*, plus the kmod-fastpath package (fastpath/).
#
# DOWNLOAD_ONLY=1: stop after fetching the sources.
# TOOLCHAIN_CACHE=<dir>: keep the finished tools + toolchain (most of the build time)
#     there as toolchain.tar.zst, and start from it when it exists. For CI, whose
#     volumes are always empty. When the steps before "saving the toolchain" change,
#     raise TOOLCHAIN_REV in .github/workflows/build.yml.
# TOOLCHAIN_ONLY=1: stop after the toolchain (CI uploads its cache before the kernel).
#
# Full OpenWrt source build in the Docker volume owrt-src-<version> (~15 GB). The release's
# config.buildinfo is used with CONFIG_ALL/ALL_NONSHARED off but CONFIG_ALL_KMODS
# on: kmods select kernel options, and without them the kernel .config (and so the
# module ABI) would differ from the release. The script checks that the result's
# .config is identical to the SDK's, so the release's kmods still load.
set -euo pipefail
H=$(cd "$(dirname "$0")/.." && pwd)
V=${OWRT_VERSION:-25.12.7}
FASTPATH=${FASTPATH:-0}
if [ "$FASTPATH" = 1 ]; then KP=$H/patches/kernel-fastpath; OUT=$H/build/out-kernel-fastpath
else KP=$H/patches/kernel; OUT=$H/build/out-kernel; fi
mkdir -p "$OUT" "$H/build/dl"
(cd "$H/build/dl" && ../fetch.sh "$V" config.buildinfo)
TC=()
if [ -n "${TOOLCHAIN_CACHE:-}" ]; then
	mkdir -p "$TOOLCHAIN_CACHE"
	TC=(-v "$(cd "$TOOLCHAIN_CACHE" && pwd):/tc")
fi

docker run --rm --platform linux/amd64 \
	-v "owrt-src-${V//./}:/work" \
	-v "owrt-sdk-${V//./}:/sdk:ro" \
	-v "$KP:/kpatches:ro" \
	-v "$H/fastpath:/fastpath:ro" \
	-v "$OUT:/out" \
	-v "$H/build/dl:/dl:ro" ${TC[@]+"${TC[@]}"} \
	-e DOWNLOAD_ONLY="${DOWNLOAD_ONLY:-}" -e TOOLCHAIN_ONLY="${TOOLCHAIN_ONLY:-}" \
	-e V="$V" -e FASTPATH="$FASTPATH" \
	owrt-sdk-env bash -c '
set -euo pipefail
cd /work
if [ ! -d openwrt ] && [ -f /tc/toolchain.tar.zst ]; then
	echo "== tools + toolchain from the cache"
	zstd -dc /tc/toolchain.tar.zst | tar -xf - && [ -f openwrt/.toolchain-cached ] \
		|| { echo "!! unusable, building them instead"; rm -rf openwrt /tc/toolchain.tar.zst; }
fi
if [ ! -d openwrt ]; then
	git clone -q --branch v$V --depth 1 https://github.com/openwrt/openwrt.git openwrt
fi
cd openwrt
git describe --tags 2>/dev/null || true
if [ ! -f .config.done ]; then
	# the feeds (pinned commits) from GitHub, OpenWrt'"'"'s own mirror of git.openwrt.org
	export GIT_CONFIG_COUNT=2 \
		GIT_CONFIG_KEY_0=url.https://github.com/openwrt/.insteadOf GIT_CONFIG_VALUE_0=https://git.openwrt.org/feed/ \
		GIT_CONFIG_KEY_1=url.https://github.com/openwrt/.insteadOf GIT_CONFIG_VALUE_1=https://git.openwrt.org/project/
	{ ./scripts/feeds update -a && ./scripts/feeds install -a; } >/work/feeds.log 2>&1 || { tail -n 20 /work/feeds.log; exit 1; }
	unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_KEY_1 GIT_CONFIG_VALUE_1
	cat /dl/config.buildinfo > .config
	sed -i -e "s/^CONFIG_ALL=y/# CONFIG_ALL is not set/" \
	       -e "s/^CONFIG_ALL_NONSHARED=y/# CONFIG_ALL_NONSHARED is not set/" .config
	grep -q "^CONFIG_ALL_KMODS=y" .config || echo CONFIG_ALL_KMODS=y >> .config
	make defconfig >/dev/null
	touch .config.done
fi
# sources from the OpenWrt mirror first: some upstream sites (sourceware.org) crawl
# at a few hundred bytes/s from some networks, and a slow download never fails
# over to the mirror on its own
if ! grep -q "^CONFIG_LOCALMIRROR=\"https://sources.cdn.openwrt.org\"" .config; then
	sed -i "/CONFIG_LOCALMIRROR/d" .config
	echo "CONFIG_LOCALMIRROR=\"https://sources.cdn.openwrt.org\"" >> .config
	make defconfig >/dev/null
fi
# All sources first, with OpenWrt'"'"'s own "make download" minus the package sources. It
# builds flock and zstd before anything else: without flock two packages with the same
# source (gcc initial + final) collide, without its zstd sources packed from git get
# another checksum. A server below 100 KB/s for 20 s is dropped and the next mirror
# tried; anything still missing is fetched by the build itself, without that limit.
echo "== sources"
SRC="tools/download toolchain/download target/linux/download"
[ ! -f .toolchain-cached ] || SRC=target/linux/download
# what the kmod-fastpath step needs besides the kernel (linux-firmware: 670 MB)
[ "$FASTPATH" != 1 ] || SRC="$SRC package/firmware/linux-firmware/download package/system/apk/download package/utils/lua/download"
mkdir -p dl
# up to 3 rounds: a file fails when the main server drops out for a moment and no other has it
for i in 1 2 3; do
	CURL_OPTIONS="--retry 0 --speed-limit 100000 --speed-time 20" \
		make -k download DOWNLOAD_DIRS="$SRC" -j4 >/work/download.log 2>&1 || true
	grep "ERROR:" /work/download.log || break
	echo "(round $i of 3; after the last one the build itself tries again)"
done
rm -f dl/*.dl dl/*.hash
du -sh dl
[ -z "$DOWNLOAD_ONLY" ] || exit 0
if [ ! -f .toolchain-cached ]; then
	echo "== tools + toolchain (first run: most of the time)"
	toolchain() { make tools/install toolchain/install -j"$(nproc)" V=s >"$1" 2>&1; }
	errors() { grep -nE "error:|\*\*\* |Killed|No space left" "$1" | tail -n 25 | cut -c1-300 || true; }
	# hours of work: show the real error and go on from there once before giving up
	toolchain /work/toolchain.log || {
		echo "!! failed:"; errors /work/toolchain.log
		echo "== second try"
		toolchain /work/toolchain2.log || { errors /work/toolchain2.log; tail -n 40 /work/toolchain2.log; exit 1; }
	}
	if [ -d /tc ] && [ ! -f /tc/toolchain.tar.zst ]; then
		echo "== saving the toolchain"
		# the tree without sources and build directories; none of our patches are in it yet
		touch .toolchain-cached
		tar -C /work --exclude="openwrt/dl" --exclude="openwrt/feeds/*/.git" \
			--exclude="openwrt/build_dir/host" --exclude="openwrt/build_dir/toolchain-*" -cf - openwrt \
			| zstd -q -f -T0 -6 -o /tc/toolchain.tmp && mv /tc/toolchain.tmp /tc/toolchain.tar.zst \
			|| { echo "!! could not save it, continuing without"; rm -f /tc/toolchain.tmp; }
		rm -f .toolchain-cached
		ls -lh /tc
	fi
fi
[ -z "$TOOLCHAIN_ONLY" ] || exit 0
# the volume is shared between variants: drop the other variant'"'"'s patches first
for p in 950-net-bgmac-64-byte-tx-dma-bursts.patch 323-net-bgmac-add-a-receive-fast-path-hook.patch 324-net-bgmac-rx-headroom-for-wl.patch; do
	rm -f "target/linux/bcm53xx/patches-6.12/$p"
done
for p in /kpatches/*.patch; do
	cp "$p" target/linux/bcm53xx/patches-6.12/
	echo "patch: $(basename "$p")"
done
echo "== kernel"
make target/linux/clean target/linux/compile -j"$(nproc)" V=s >/work/kernel.log 2>&1 || {
	tail -n 40 /work/kernel.log
	[ ! -f .toolchain-cached ] || echo "!! built with the cached toolchain; if that is the cause, raise TOOLCHAIN_REV (build.yml)" >&2
	exit 1
}
K=$(ls -d build_dir/target-*/linux-bcm53xx_generic/linux-6.12*)
for p in /kpatches/*.patch; do
	grep -q "Applying.*$(basename "$p")" /work/kernel.log || { echo "!! $(basename "$p") was not applied" >&2; exit 1; }
done
S=$(ls -d /sdk/sdk/build_dir/target-*/linux-bcm53xx_generic/linux-6.12*)
if cmp -s "$K/.config" "$S/.config"; then echo "kernel .config = SDK .config (release kmods load)"
else echo "!! kernel .config differs from the SDK: release kmods may not load" >&2; diff "$S/.config" "$K/.config" | head -20; exit 1; fi
cp "$K/arch/arm/boot/zImage" /out/zImage
if [ "$FASTPATH" = 1 ]; then
	echo "== kmod-fastpath"
	rm -rf package/kernel/fastpath
	cp -r /fastpath package/kernel/fastpath
	grep -q "^CONFIG_PACKAGE_kmod-fastpath=m" .config || { echo CONFIG_PACKAGE_kmod-fastpath=m >> .config; make defconfig >/dev/null; }
	make package/kernel/fastpath/clean package/kernel/fastpath/compile V=s >/work/fastpath.log 2>&1 || { tail -n 40 /work/fastpath.log; exit 1; }
	cp "$(find build_dir/target-*/linux-bcm53xx_generic/fastpath -name fastpath.ko | head -n1)" /out/fastpath.ko
	find bin/targets/bcm53xx/generic/packages -name "kmod-fastpath*" -exec cp {} /out/ \;
	# the package must not have changed the kernel .config
	cmp -s "$K/.config" "$S/.config" || { echo "!! kernel .config changed by kmod-fastpath" >&2; exit 1; }
fi
'
[ -z "${DOWNLOAD_ONLY:-}${TOOLCHAIN_ONLY:-}" ] || exit 0
ls -l "$OUT/zImage" && shasum -a 256 "$OUT/zImage"
