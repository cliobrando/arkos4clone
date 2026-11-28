#!/bin/bash
# The 32-bit (armhf) half of the sound equalizer (usr/local/bin/speakereq).
#
#   scripts/alsaequal/build-armhf.sh [--install]
#
# speakereq makes the system default ALSA device an alsaequal + CAPS chain,
# so every program opening "default" loads those plugins, also the 32-bit
# ones (retroarch32 and its cores). The arm64 halves come from Debian
# (EXTRA_PACKAGES in scripts/upgrade_rootfs.sh); the armhf ones cannot:
# libasound2-plugin-equal:armhf depends on caps:armhf, and caps cannot be
# installed for both architectures (/usr/lib/ladspa/caps.so), so apt swaps
# the arm64 packages out. This script builds them as plain files:
#
# - libasound_module_pcm_equal.so: Debian's alsaequal 0.6-8 source with its
#   patches, plus 0001 here: the control file header used unsigned long,
#   4 bytes on armhf and 8 on arm64, so a 32-bit program rejected the
#   control file speakereq writes and did not play at all.
# - libspeakereq-caps.so: caps.so from Debian's caps 0.9.26-1 armhf
#   package. speakereq's ALSA config loads CAPS by that bare name, so each
#   loader finds its own copy in its library directory
#   (usr/lib/aarch64-linux-gnu/libspeakereq-caps.so links to the arm64
#   /usr/lib/ladspa/caps.so).
#
# Needs curl, dpkg-deb and arm-linux-gnueabihf-gcc on the host. Output in build-work/alsaequal-armhf; --install copies the
# two files into rootfs/dArkOS.
set -euo pipefail
INSTALL="${1:-}"

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="$REPO/build-work/alsaequal-armhf"
ROOTFS="$REPO/rootfs/dArkOS/usr/lib/arm-linux-gnueabihf"
POOL=https://deb.debian.org/debian/pool/main
SRC=(
  "a/alsaequal/alsaequal_0.6.orig.tar.bz2 916e7d152added24617efc350142438a46099efe062bd8781d36dbf10b4e6ff0"
  "a/alsaequal/alsaequal_0.6-8.debian.tar.xz efef1bdf716b8e0441580e58dc0c53672df0754abf8f91349324a404c1637d67"
  "c/caps/caps_0.9.26-1_armhf.deb 21fc6a02ed963c6e4fb2a48e4cc6587020f6a2d4d92f157a53dd1d884818ef3e"
  # the image's ALSA (trixie, 1.2.14): headers of a newer one use symbols
  # it lacks (snd_lib_log), and the plugin cannot load
  "a/alsa-lib/libasound2-dev_1.2.14-1+deb13u1_armhf.deb 33f97b006987d6b783ce669dd49f08e224c1e21b9791279a1b6982fd8943d4b2"
  "a/alsa-lib/libasound2t64_1.2.14-1+deb13u1_armhf.deb 7216334fad7b64dc619a3aba8910c3ae36ffe0737c9bf94a558caffcaaa7ef80"
)
CC=arm-linux-gnueabihf-gcc

command -v $CC >/dev/null || { echo "$CC not found (gcc-arm-linux-gnueabihf)" >&2; exit 1; }

rm -rf "$OUT"; mkdir -p "$OUT/dl"
for s in "${SRC[@]}"; do
  set -- $s
  f="$OUT/dl/$(basename "$1")"
  curl -fsSL -o "$f" "$POOL/$1"
  echo "$2  $f" | sha256sum -c --quiet
done

cd "$OUT"
dpkg-deb -x dl/libasound2-dev_*_armhf.deb alsa
dpkg-deb -x dl/libasound2t64_*_armhf.deb alsa
tar xjf dl/alsaequal_0.6.orig.tar.bz2
tar xJf dl/alsaequal_0.6-8.debian.tar.xz -C alsaequal
cd alsaequal
# Debian's 02 patch drops the bundled ladspa.h for ladspa-sdk's; keep it
mkdir -p inc && cp ladspa.h inc/
for p in $(cat debian/patches/series) ; do patch -s -p1 < "debian/patches/$p"; done
patch -s -p1 < "$REPO/scripts/alsaequal/0001-control-file-fixed-width-header.patch"

make -s CC=$CC LD=$CC LIBDIR=lib/arm-linux-gnueabihf \
  CFLAGS="-O2 -mcpu=cortex-a35 -mfpu=neon-fp-armv8 -mfloat-abi=hard -I. -Iinc -I$OUT/alsa/usr/include -Wall -funroll-loops -ffast-math -fPIC -DPIC" \
  LDFLAGS="-shared -L$OUT/alsa/usr/lib/arm-linux-gnueabihf" libasound_module_pcm_equal.so
cp libasound_module_pcm_equal.so "$OUT/"

cd "$OUT"
dpkg-deb -x dl/caps_0.9.26-1_armhf.deb caps
cp caps/usr/lib/ladspa/caps.so libspeakereq-caps.so
file libasound_module_pcm_equal.so libspeakereq-caps.so

if [ "$INSTALL" = --install ]; then
  install -D -m 644 libasound_module_pcm_equal.so "$ROOTFS/alsa-lib/libasound_module_pcm_equal.so"
  install -D -m 644 libspeakereq-caps.so "$ROOTFS/libspeakereq-caps.so"
  echo "installed into $ROOTFS"
fi
