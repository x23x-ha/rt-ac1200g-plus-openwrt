#!/bin/bash
# fetch.sh VERSION FILE...
# OpenWrt release files (bcm53xx/generic) into the current directory.
# downloads.openwrt.org sometimes crawls or stalls: a server below 1 MB/s for 20 s
# is dropped and the next mirror continues the file (second round: below 20 KB/s).
# Every file must match the official sha256sums, which only ever come from
# downloads.openwrt.org.
set -euo pipefail
V=$1; shift
P=releases/$V/targets/bcm53xx/generic
MIRRORS=${MIRRORS:-https://downloads.openwrt.org
	https://ftp.halifax.rwth-aachen.de/openwrt
	https://ftp.snt.utwente.nl/pub/software/openwrt
	https://mirror.berlin.freifunk.net/downloads.openwrt.org}
sha() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }

sums=
for try in 1 2 3 4 5; do
	sums=$(curl -fsSL --connect-timeout 10 -m 30 "https://downloads.openwrt.org/$P/sha256sums") && break
	sleep 5
done
[ -n "$sums" ] || { echo "!! no sha256sums from downloads.openwrt.org" >&2; exit 1; }

for f in "$@"; do
	want=$(printf '%s\n' "$sums" | awk -v f="*$f" '$2 == f {print $1}')
	[ -n "$want" ] || { echo "!! $f is not in the release's sha256sums" >&2; exit 1; }
	if [ -f "$f" ] && [ "$(sha "$f")" = "$want" ]; then echo "$f: OK (already here)"; continue; fi
	rm -f "$f.part"; ok=
	for min in 1000000 20000; do for m in $MIRRORS; do
		curl -fsSL -C - --connect-timeout 10 --speed-limit $min --speed-time 20 -o "$f.part" "$m/$P/$f" \
			|| { echo "$f: $m failed or too slow, trying the next mirror"; continue; }
		if [ "$(sha "$f.part")" = "$want" ]; then mv "$f.part" "$f"; echo "$f: OK ($m)"; ok=1; break 2; fi
		echo "$f: wrong checksum from $m, starting over"; rm -f "$f.part"
	done; done
	[ -n "$ok" ] || { echo "!! $f: no mirror worked" >&2; exit 1; }
done
