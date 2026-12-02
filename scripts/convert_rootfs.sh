#!/usr/bin/env bash
set -euo pipefail

# Convert the image's root partition (p2) from btrfs to ext4, or to F2FS with ARKOS_ROOTFS=f2fs
# Usage: sudo ./convert_rootfs.sh <image file path>
#
# Why ext4 by default (and not f2fs): only the R36 Ultra's 7.3 kernel has f2fs built in; the
# others (4.4.189, 5.10, 6.1, 7.1) have only ext4 and btrfs. An F2FS image therefore boots only
# on the R36 Ultra with 7.3: the BOOT partition gets a rootfs.f2fs marker, and dtb_selector then
# offers no other kernel. For a root partition that is mostly read, ext4 also avoids btrfs's costs on a
# slow SD card and a weak CPU: no decompression (a compressed extent is up to 128KiB, so a 4KiB
# random read decompresses the whole extent), no data checksumming, and a smaller metadata tree.
#
# Steps: copy p2 contents to a staging dir in the work dir -> mkfs.ext4 with the same label/UUID
# -> copy back -> rewrite the root line in /etc/fstab and /boot/fstab.exfat (first boot copies the
# latter over the former). Does nothing if p2 is not btrfs.

IMG="${1:-}"
[[ -n "$IMG" && -f "$IMG" ]] || { echo "Usage: $0 <image file path>"; exit 1; }
TARGET="${ARKOS_ROOTFS:-ext4}"
case "$TARGET" in
  ext4|f2fs) ;;
  *) echo "[ERROR] ARKOS_ROOTFS=$TARGET: use ext4 or f2fs"; exit 1 ;;
esac

WORK_BASE="${ARKOS_WORK_DIR:-$(pwd)}"
STAGE="${WORK_BASE}/rootfs_stage"
OLD_MNT="${WORK_BASE}/rootfs_old"
NEW_MNT="${WORK_BASE}/rootfs_new"
BOOT_MNT="${WORK_BASE}/rootfs_boot"

LOOP=""
cleanup() {
  for m in "$BOOT_MNT" "$NEW_MNT" "$OLD_MNT"; do
    mountpoint -q "$m" && umount "$m"
    rmdir "$m" 2>/dev/null || true
  done
  [[ -n "$LOOP" ]] && losetup -d "$LOOP" 2>/dev/null || true
  rm -rf "$STAGE"
}
trap cleanup EXIT

LOOP="$(losetup --find -P --show "$IMG")"
udevadm settle 2>/dev/null || sleep 1
P1="${LOOP}p1"
P2="${LOOP}p2"

FS="$(blkid -s TYPE -o value "$P2" || true)"
if [[ "$FS" != "btrfs" ]]; then
  echo "p2 is ${FS:-unknown}, not btrfs, no conversion needed"
  exit 0
fi

LABEL="$(blkid -s LABEL -o value "$P2" || true)"
UUID="$(blkid -s UUID -o value "$P2" || true)"
echo "== p2 is btrfs (label: ${LABEL:-none}, UUID: ${UUID:-none}), converting to $TARGET =="

mkdir -p "$OLD_MNT" "$NEW_MNT" "$BOOT_MNT"
btrfs device scan --forget 2>/dev/null || true
mount -t btrfs -o ro "$P2" "$OLD_MNT"

# rsync -x would skip nested subvolumes (they have their own st_dev), so copy without it;
# list them so a snapshot that would get copied as plain files is visible in the log
SUBVOLS="$(btrfs subvolume list "$OLD_MNT" 2>/dev/null || true)"
if [[ -n "$SUBVOLS" ]]; then
  echo "[WARN] p2 has subvolumes, they are copied as plain directories:"
  echo "$SUBVOLS"
fi

# The staging dir must keep owners, hard links, ACLs and xattrs (e.g. security.capability)
STAGE_FS="$(df --output=fstype "$WORK_BASE" | tail -1)"
case "$STAGE_FS" in
  ext4|xfs|btrfs|f2fs|tmpfs) ;;
  *) echo "[ERROR] Work dir is on $STAGE_FS, which cannot keep Linux owners/xattrs; use an ext4 work dir"; exit 1 ;;
esac

USED_KB="$(du -s --apparent-size -k "$OLD_MNT" | cut -f1)"
AVAIL_KB="$(df -k --output=avail "$WORK_BASE" | tail -1)"
P2_KB=$(( $(blockdev --getsize64 "$P2") / 1024 ))
echo "Uncompressed size: $(( USED_KB / 1024 ))MiB, p2: $(( P2_KB / 1024 ))MiB, free in work dir: $(( AVAIL_KB / 1024 ))MiB"
# ext4 needs room for inode tables and the journal on top of the data
(( USED_KB * 110 / 100 < P2_KB )) || { echo "[ERROR] Uncompressed root does not fit in p2"; exit 1; }
(( USED_KB * 110 / 100 < AVAIL_KB )) || { echo "[ERROR] Not enough free space in the work dir for staging"; exit 1; }

# btrfs.* are btrfs properties exposed as xattrs (e.g. btrfs.compression), ext4 rejects them
RSYNC_OPTS=(-aHAX --numeric-ids --filter='-x btrfs.*')

echo "== Copying p2 -> staging dir =="
rm -rf "$STAGE"
mkdir -p "$STAGE"
rsync "${RSYNC_OPTS[@]}" "$OLD_MNT/" "$STAGE/"
umount "$OLD_MNT"

# mkfs options, chosen for the 4.4 kernel and for reads:
#  ^orphan_file (e2fsprogs >= 1.47 default) needs kernel 5.15+, the image would not mount
#  ^metadata_csum_seed: only useful for changing the UUID later, keep the feature set conservative
#  lazy_itable_init=0/lazy_journal_init=0: initialize inode tables and journal now, so the device
#  does not spend its first boots writing them in the background (ext4lazyinit) while ES loads;
#  the zeroed blocks cost nothing after fstrim + xz
#  -N 262144: the root holds ~100k files; the default (one inode per 16KiB) would reserve ~720k
#  inodes, ~180MiB of inode tables in a partition that is already nearly full
#  -m 1: the default 5% reserve is 600MiB on 12G; ROMs and saves live on p3, not here
MKFS_FEATURES="^metadata_csum_seed"
E2FS_VER="$(mke2fs -V 2>&1 | awk 'NR==1 {print $2}')"
if [[ "$(printf '%s\n1.47\n' "$E2FS_VER" | sort -V | head -1)" == "1.47" ]]; then
  MKFS_FEATURES="$MKFS_FEATURES,^orphan_file"
fi

wipefs -a -q "$P2"
if [[ "$TARGET" == f2fs ]]; then
  # same features as a card converted by hand: extended attributes (ACLs, capabilities) and
  # checksummed inodes and superblock
  echo "== Formatting p2 as F2FS =="
  mkfs.f2fs -f -q ${LABEL:+-l "$LABEL"} ${UUID:+-U "$UUID"} \
    -O extra_attr,inode_checksum,sb_checksum "$P2"
else
  echo "== Formatting p2 as ext4 (e2fsprogs $E2FS_VER, -O $MKFS_FEATURES) =="
  mkfs.ext4 -F -q -b 4096 -N 262144 -m 1 \
    ${LABEL:+-L "$LABEL"} ${UUID:+-U "$UUID"} \
    -O "$MKFS_FEATURES" \
    -E lazy_itable_init=0,lazy_journal_init=0 \
    "$P2"
fi

echo "== Copying staging dir -> new p2 =="
mount -t "$TARGET" "$P2" "$NEW_MNT"
rsync "${RSYNC_OPTS[@]}" "$STAGE/" "$NEW_MNT/"
rm -rf "$STAGE"

# Root line: ext4, noatime (reads never cause metadata writes), fsck pass 1. F2FS: discard, as
# F2FS forgets space freed while it is off (the trims are throttled for the SD card by
# /etc/tmpfiles.d/f2fs-discard.conf), background_gc=off, and pass 0: the initramfs checks the root
# with fsck.f2fs. With the background cleaner on, the R36 Ultra's card took 6-8 s to finish a
# checkpoint 4-5 times every 10 minutes (the cleaner's data moves were still in flight); off: none.
# F2FS then cleans only when it runs out of free segments.
# Any other btrfs line (e.g. a subvolume mounted on /home) has no ext4 equivalent: fail loudly.
fix_fstab() {
  local f="$1"
  [[ -f "$f" ]] || { echo "  $f not found, skipping"; return 0; }
  if awk '$1 !~ /^#/ && $2 != "/" && $3 == "btrfs"' "$f" | grep -q .; then
    echo "[ERROR] $f has btrfs mounts other than /:"
    awk '$1 !~ /^#/ && $2 != "/" && $3 == "btrfs"' "$f"
    exit 1
  fi
  local opts="defaults,noatime,commit=30" pass=1
  [[ "$TARGET" == f2fs ]] && { opts="defaults,noatime,discard,background_gc=off"; pass=0; }
  awk -v fs="$TARGET" -v opts="$opts" -v pass="$pass" \
    'BEGIN {OFS="\t"} $1 !~ /^#/ && $2 == "/" {$3 = fs; $4 = opts; $5 = ($5 == "" ? 0 : $5); $6 = pass} {print}' \
    "$f" > "$f.new"
  cat "$f.new" > "$f"
  rm -f "$f.new"
  echo "  $f: $(awk '$1 !~ /^#/ && $2 == "/"' "$f")"
}

# The initramfs runs "fsck -t <type>" on the root at every boot, but it was built while the root
# was btrfs and only carries fsck.btrfs. Without fsck.ext4, fsck exits 8 and the initramfs prints
# "File system check failed" and sleeps 5 seconds on every boot. Rebuilding it needs an arm64
# chroot, so instead add a cpio with e2fsck and its libraries after the original one and rewrite
# the uImage header. Both cpio archives go in one gzip stream: the Rockchip 4.4 kernel stops
# unpacking after the first compressed member (a CONFIG_ARCH_ROCKCHIP patch in init/initramfs.c),
# so a second gzip member would be ignored there.
add_fsck_ext4_to_initrd() {
  local initrd="$BOOT_MNT/uInitrd"
  [[ -f "$initrd" ]] || { echo "  $initrd not found, skipping"; return 0; }
  local add="${WORK_BASE}/initrd_add"
  local libdir=usr/lib/aarch64-linux-gnu
  rm -rf "$add" "$add.cpio"
  mkdir -p "$add/usr/sbin" "$add/$libdir"
  cp -L "$NEW_MNT/usr/sbin/e2fsck" "$add/usr/sbin/e2fsck"
  ln -s e2fsck "$add/usr/sbin/fsck.ext4"
  # libblkid and libuuid are already in the initramfs (util-linux)
  for lib in libext2fs.so.2 libcom_err.so.2 libe2p.so.2; do
    cp -L "$NEW_MNT/$libdir/$lib" "$add/$libdir/$lib"
  done
  # Files only: the directories already exist in the initramfs and a directory entry would reset
  # their mode
  (cd "$add" && find . ! -type d | LC_ALL=C sort | cpio -o -H newc -R 0:0 --quiet) > "$add.cpio"
  rm -rf "$add"

  # Legacy uImage header: 64 bytes, big endian; size at 12, data CRC at 24, header CRC at 4.
  # boot.ini loads the initrd at 0x01100000 and the dtb at 0x01f00000, so it must stay under 14MiB.
  python3 -I - "$initrd" "$add.cpio" <<'PY'
import gzip, struct, sys, zlib
path, extra = sys.argv[1], sys.argv[2]
d = open(path, "rb").read()
hdr = bytearray(d[:64])
magic, size = struct.unpack_from(">I", hdr, 0)[0], struct.unpack_from(">I", hdr, 12)[0]
img_type, comp = hdr[30], hdr[31]
if magic != 0x27051956 or img_type != 3 or comp != 0:
    sys.exit("uInitrd is not an uncompressed legacy ramdisk uImage")
# The initramfs must be a single gzip member (anything after it may only be zero padding)
dec = zlib.decompressobj(31)
try:
    cpio = dec.decompress(d[64:64 + size]) + dec.flush()
except zlib.error:
    sys.exit("initramfs is not gzip compressed")
if not dec.eof or dec.unused_data.strip(b"\0"):
    sys.exit("initramfs is not a single gzip member")
# Each cpio header must start 4-byte aligned in the unpacked stream
cpio += b"\0" * (-len(cpio) % 4) + open(extra, "rb").read()
# gzip, not zstd: the 4.4 kernel cannot unpack a zstd initramfs
payload = gzip.compress(cpio, 9, mtime=0)
if 64 + len(payload) > 0x01f00000 - 0x01100000:
    sys.exit("new uInitrd would overlap the dtb load address")
struct.pack_into(">I", hdr, 12, len(payload))
struct.pack_into(">I", hdr, 24, zlib.crc32(payload))
struct.pack_into(">I", hdr, 4, 0)
struct.pack_into(">I", hdr, 4, zlib.crc32(bytes(hdr)))
open(path + ".new", "wb").write(bytes(hdr) + payload)
print(f"  uInitrd: {len(d)} -> {64 + len(payload)} bytes")
PY
  mv "$initrd.new" "$initrd"
  rm -f "$add.cpio"
}

echo "== Updating fstab root entries =="
fix_fstab "$NEW_MNT/etc/fstab"
mount "$P1" "$BOOT_MNT"
fix_fstab "$BOOT_MNT/fstab.exfat"
if [[ "$TARGET" == f2fs ]]; then
  echo "F2FS root: only the 7.3 kernel can mount it (read by dtb_selector)" > "$BOOT_MNT/rootfs.f2fs"
else
  rm -f "$BOOT_MNT/rootfs.f2fs"
fi
echo "== Adding fsck.ext4 to the initramfs =="
add_fsck_ext4_to_initrd
echo "== Slimming the initramfs =="
python3 -I "$(dirname "$(readlink -f "$0")")/slim_initrd.py" "$BOOT_MNT/uInitrd" ||
  echo "  slim_initrd failed, keeping the full initramfs"
umount "$BOOT_MNT"

umount "$NEW_MNT"
if [[ "$TARGET" == f2fs ]]; then
  fsck.f2fs -f "$P2" > /dev/null || { echo "[ERROR] fsck.f2fs failed on new p2"; exit 1; }
else
  e2fsck -fy "$P2" > /dev/null || (( $? <= 1 )) || { echo "[ERROR] e2fsck failed on new p2"; exit 1; }
fi
echo "== p2 converted to $TARGET =="
