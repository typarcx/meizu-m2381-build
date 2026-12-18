#!/usr/bin/env bash
set -euo pipefail

BASE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
WORKSPACE="$BASE_DIR"
SOURCE_DIR="$WORKSPACE/source"
OEM_DIR="${OEM_DIR:-$(dirname -- "$WORKSPACE")/原厂}"
KERNEL_SRC="${KERNEL_SRC:-$(dirname -- "$WORKSPACE")/meizu20-linux}"
KERNEL_CONFIG="$KERNEL_SRC/.config"
KERNEL_IMAGE="$KERNEL_SRC/arch/arm64/boot/Image"
KERNEL_DTB="$KERNEL_SRC/arch/arm64/boot/dts/qcom/sm8550-meizu-20.dtb"
ARCH_ROOTFS="$SOURCE_DIR/userdata/arch-rootfs.tar.gz"
ROOTFS_IMAGE=
ROOTFS_BUILD_IMAGE=
MODULES_ARCHIVE="$SOURCE_DIR/userdata/kernel-modules.tar.gz"
DTBO_SOURCE="$SOURCE_DIR/dtbo/dtbo.dts"
INIT_SOURCE="$SOURCE_DIR/init_boot/init.c"
VENDOR_BOOT_DIR="$SOURCE_DIR/vendor_boot"
OEM_BOOT="$OEM_DIR/boot_a.img"
OEM_INIT_BOOT="$OEM_DIR/init_boot_a.img"
OEM_VENDOR_BOOT="$OEM_DIR/vendor_boot_a.img"
AVB_KEY="$HOME/.local/share/meizu-m2381-avb/boot-arch-key.pem"
BOOT_SIZE=100663296
INIT_BOOT_SIZE=8388608
VENDOR_BOOT_SIZE=100663296
DTBO_SIZE=25165824

# Kernel early root lookup (block/early-lookup.c early_lookup_bdev) only knows
# PARTUUID=/PARTLABEL=/dev paths, not filesystem UUID=. Since init_boot has no
# ramdisk the kernel must resolve root itself, so use the userdata GPT unique
# partition GUID from the OEM partition table (gpt_main0.bin). The same
# value is also present in the DTB /chosen/bootargs and asserted below.
ROOT_PARTUUID="2ecf7789-537d-16df-f8f0-dbba2d080798"

# The OEM super GPT partition (LUN0, 8 GiB) is reused as a plain Linux data
# volume: mkfs.ext4 on the raw partition, mounted by PARTUUID. No GPT change,
# no Android liblp/dm-linear involved.
DATA_PARTUUID="225b2e95-f074-13b3-b602-8b0134685971"
DATA_MOUNT="/data"

USB_SERIAL_DEBUG=0
IMAGE_SUFFIX=
CHECKSUM_FILENAME=SHA256SUMS.txt
case "${1:-}" in
	'')
		;;
	--usb-serial-debug)
		USB_SERIAL_DEBUG=1
		IMAGE_SUFFIX=-debug
		CHECKSUM_FILENAME=SHA256SUMS-debug.txt
		;;
	*)
		printf 'Usage: %s [--usb-serial-debug]\n' "$0" >&2
		exit 2
		;;
esac

if [[ "$USB_SERIAL_DEBUG" -eq 1 ]]; then
	SPOOF_EXTRA='console=ttyGS0,115200n8 loglevel=7 ignore_loglevel root=PARTUUID='"$ROOT_PARTUUID"' rootwait'
	SPOOF_DIR="$WORKSPACE/spoof-debug"
else
	SPOOF_EXTRA='console=ttyMSM0,115200n8 earlycon loglevel=7 ignore_loglevel root=PARTUUID='"$ROOT_PARTUUID"' rootwait'
	SPOOF_DIR="$WORKSPACE/spoof"
fi
ROOTFS_IMAGE="$SPOOF_DIR/userdata.img"

BOOT_FILENAME="boot${IMAGE_SUFFIX}.img"
INIT_BOOT_FILENAME="init_boot${IMAGE_SUFFIX}.img"
VENDOR_BOOT_FILENAME="vendor_boot${IMAGE_SUFFIX}.img"
VBMETA_FILENAME="vbmeta${IMAGE_SUFFIX}.img"

die() {
	printf 'ERROR: %s\n' "$*" >&2
	exit 1
}

sparse_ext4_uuid() {
	python3 - "$1" "$2" <<'PY'
import struct
import sys
import uuid

path, expected_size = sys.argv[1], int(sys.argv[2])
with open(path, "rb") as image:
    header = image.read(28)
    if len(header) != 28:
        raise SystemExit("invalid Android sparse image header")
    magic, _, _, file_header_size, chunk_header_size, block_size, blocks, chunks, _ = \
        struct.unpack("<IHHHHIIII", header)
    if magic != 0xED26FF3A or block_size != 4096:
        raise SystemExit("userdata image must be Android sparse ext4 with 4 KiB blocks")
    if blocks * block_size != expected_size:
        raise SystemExit("userdata sparse image does not match the OEM partition size")

    image.seek(file_header_size)
    first_block = None
    for _ in range(chunks):
        chunk_header = image.read(chunk_header_size)
        if len(chunk_header) != chunk_header_size:
            raise SystemExit("truncated Android sparse chunk header")
        chunk_type, _, chunk_blocks, total_size = struct.unpack_from(
            "<HHII", chunk_header
        )
        payload_size = total_size - chunk_header_size
        if payload_size < 0:
            raise SystemExit("invalid Android sparse chunk size")
        if chunk_blocks:
            if chunk_type == 0xCAC1:
                first_block = image.read(block_size)
            elif chunk_type == 0xCAC2:
                pattern = image.read(4)
                first_block = (pattern * (block_size // 4))[:block_size]
            elif chunk_type == 0xCAC3:
                first_block = bytes(block_size)
            else:
                raise SystemExit(f"unsupported sparse chunk type: {chunk_type:#x}")
            break
        image.seek(payload_size, 1)

if first_block is None or first_block[1024 + 0x38:1024 + 0x3A] != b"\x53\xef":
    raise SystemExit("userdata sparse image does not contain an ext4 superblock")
root_uuid = uuid.UUID(bytes=first_block[1024 + 0x68:1024 + 0x78])
if root_uuid.int == 0:
    raise SystemExit("userdata ext4 UUID is empty")
print(root_uuid)
PY
}

for cmd in avbtool aarch64-linux-gnu-gcc bsdtar cpio dtc e2fsck fakeroot git \
	img2simg make mkbootimg mke2fs nproc python3 sha256sum sort tar \
	unpack_bootimg zstd; do
	command -v "$cmd" >/dev/null || die "required command not found: $cmd"
done

# Kernel dependency is plain data (kernel.lock), not a git submodule: any local
# checkout works as long as its HEAD matches the pinned commit.
KERNEL_LOCK="$WORKSPACE/kernel.lock"
[[ -s "$KERNEL_LOCK" ]] || die "required input missing or empty: $KERNEL_LOCK"
read_kernel_lock() {
	local key=$1 k v
	while IFS='=' read -r k v || [[ -n "$k" ]]; do
		[[ "$k" == "$key" && -n "$v" ]] && { printf '%s' "$v"; return 0; }
	done < "$KERNEL_LOCK"
	die "kernel.lock missing $key"
}
KERNEL_LOCK_COMMIT=$(read_kernel_lock KERNEL_COMMIT)
[[ -e "$KERNEL_SRC/.git" ]] \
	|| die "kernel source not found at $KERNEL_SRC (run ./setup.sh or set KERNEL_SRC)"
KERNEL_SRC_HEAD=$(git -C "$KERNEL_SRC" rev-parse HEAD 2>/dev/null) \
	|| die "cannot read git HEAD in $KERNEL_SRC"
[[ "$KERNEL_SRC_HEAD" == "$KERNEL_LOCK_COMMIT" ]] \
	|| die "kernel source HEAD $KERNEL_SRC_HEAD does not match kernel.lock ($KERNEL_LOCK_COMMIT); run ./setup.sh or update kernel.lock"

for path in "$KERNEL_CONFIG" "$ARCH_ROOTFS" "$ARCH_ROOTFS.sig" "$MODULES_ARCHIVE" \
	"$DTBO_SOURCE" "$INIT_SOURCE" "$OEM_DIR/rawprogram0.xml" "$OEM_BOOT" "$OEM_INIT_BOOT" \
	"$OEM_VENDOR_BOOT" "$AVB_KEY" \
	"$VENDOR_BOOT_DIR/bootconfig" "$VENDOR_BOOT_DIR/cmdline"; do
	[[ -s "$path" ]] || die "required input missing or empty: $path"
done
for path in "$SOURCE_DIR/userdata/firmware/qcom/sm8550/meizu/"*.mbn; do
	[[ -s "$path" ]] || die "required firmware missing or empty: $path"
done

for option in CONFIG_BLK_DEV_INITRD CONFIG_RD_XZ CONFIG_DEVTMPFS \
	CONFIG_SCSI_UFSHCD CONFIG_SCSI_UFS_QCOM CONFIG_EXT4_FS CONFIG_EFI_PARTITION; do
	grep -qx "$option=y" "$KERNEL_CONFIG" || die "$option must be built into the kernel"
done
grep -qx 'CONFIG_CMDLINE=""' "$KERNEL_CONFIG" \
	|| die 'CONFIG_CMDLINE must be empty to match the OEM boot command line'
! grep -qx 'CONFIG_CMDLINE_FORCE=y' "$KERNEL_CONFIG" \
	|| die 'CONFIG_CMDLINE_FORCE must be disabled'

WORK=$(mktemp -d "$SOURCE_DIR/.android-arch-build.XXXXXX")
trap 'rm -rf -- "$WORK"' EXIT

printf '[1/5] Enabling bootconfig and rebuilding the mainline kernel and modules\n'
CONFIG_OPTIONS=(--enable BOOT_CONFIG --enable PSTORE --enable PSTORE_RAM --enable PSTORE_CONSOLE
	--module INPUT_MEIZU_CS_PRESS)
if [[ "$USB_SERIAL_DEBUG" -eq 1 ]]; then
	CONFIG_OPTIONS+=(--enable USB_DWC3_DUAL_ROLE --enable USB_G_SERIAL --enable U_SERIAL_CONSOLE)
else
	CONFIG_OPTIONS+=(--disable USB_G_SERIAL --disable U_SERIAL_CONSOLE)
fi
"$KERNEL_SRC/scripts/config" --file "$KERNEL_CONFIG" "${CONFIG_OPTIONS[@]}"
make -s -C "$KERNEL_SRC" ARCH=arm64 LLVM=1 olddefconfig
grep -qx 'CONFIG_BOOT_CONFIG=y' "$KERNEL_CONFIG" \
	|| die "CONFIG_BOOT_CONFIG could not be enabled"
for option in CONFIG_PSTORE CONFIG_PSTORE_RAM CONFIG_PSTORE_CONSOLE; do
	grep -qx "$option=y" "$KERNEL_CONFIG" \
		|| die "$option could not be enabled for ramoops diagnostics"
done
if [[ "$USB_SERIAL_DEBUG" -eq 1 ]]; then
	for option in CONFIG_USB_GADGET CONFIG_USB_DWC3_DUAL_ROLE \
		CONFIG_USB_G_SERIAL CONFIG_U_SERIAL_CONSOLE; do
		grep -qx "$option=y" "$KERNEL_CONFIG" \
			|| die "$option could not be enabled for USB serial diagnostics"
	done
fi

KERNEL_RELEASE=$(make -s -C "$KERNEL_SRC" ARCH=arm64 \
	LLVM=1 kernelrelease)

if ! make -C "$KERNEL_SRC" ARCH=arm64 LLVM=1 \
	DTC_FLAGS=-@ -j"$(nproc)" Image qcom/sm8550-meizu-20.dtb modules \
	> "$WORK/kernel-build.log" 2>&1; then
	tail -n 100 "$WORK/kernel-build.log" >&2
	die "mainline kernel build failed"
fi
tail -n 12 "$WORK/kernel-build.log"
[[ -s "$KERNEL_IMAGE" ]] || die "kernel Image was not produced"

# Always rebuild the modules archive from the current kernel tree: the staging
# directory is empty, so no stale lib/modules/<old release> can survive, and mv
# atomically replaces the previous archive.  Deterministic tar/gzip timestamps
# keep ROOT_UUID stable when the module inputs have not changed.
printf 'Rebuilding %s for %s\n' "$MODULES_ARCHIVE" "$KERNEL_RELEASE"
MODULES_STAGE="$WORK/modules-install"
mkdir -p "$MODULES_STAGE"
if ! make -s -C "$KERNEL_SRC" ARCH=arm64 LLVM=1 \
	INSTALL_MOD_PATH="$MODULES_STAGE" INSTALL_MOD_STRIP='--strip-debug' modules_install \
	> "$WORK/modules-install.log" 2>&1; then
	tail -n 60 "$WORK/modules-install.log" >&2
	die "kernel modules_install failed"
fi
tar --sort=name --mtime='UTC 1970-01-01' --owner=0 --group=0 --numeric-owner \
	-C "$MODULES_STAGE" -cf - lib | gzip -n -9 > "$WORK/kernel-modules.tar.gz"
mv -f -- "$WORK/kernel-modules.tar.gz" "$MODULES_ARCHIVE"
MODULES_RELEASE=$(tar -tzf "$MODULES_ARCHIVE" \
	| sed -n 's#^lib/modules/\([^/]*\)/modules\.dep$#\1#p' | head -n1)
[[ "$MODULES_RELEASE" == "$KERNEL_RELEASE" ]] \
	|| die "module archive release '$MODULES_RELEASE' does not match '$KERNEL_RELEASE'"

USERDATA_SIZE=$(python3 - "$OEM_DIR/rawprogram0.xml" <<'PY'
import sys
import xml.etree.ElementTree as ET

root = ET.parse(sys.argv[1]).getroot()
matches = [
    entry for entry in root.findall("program")
    if entry.get("label") == "userdata"
    and entry.get("physical_partition_number") == "0"
]
if len(matches) != 1:
    raise SystemExit("expected exactly one physical userdata partition in rawprogram0.xml")
entry = matches[0]
sectors = int(entry.attrib["num_partition_sectors"])
sector_size = int(entry.attrib["SECTOR_SIZE_IN_BYTES"])
if sectors <= 0 or sector_size != 4096:
    raise SystemExit("unsupported userdata partition geometry")
print(sectors * sector_size)
PY
)
ROOT_UUID=$(python3 - "$ARCH_ROOTFS" "$MODULES_ARCHIVE" "$KERNEL_RELEASE" <<'PY'
import hashlib
import sys
import uuid

digest = hashlib.sha256()
digest.update(b"meizu-m2381-rootfs-v4\0")
digest.update(sys.argv[3].encode())
for path in sys.argv[1:3]:
    with open(path, "rb") as archive:
        while chunk := archive.read(8 * 1024 * 1024):
            digest.update(chunk)
print(uuid.uuid5(uuid.NAMESPACE_URL, digest.hexdigest()))
PY
)
ROOTFS_BUILD_IMAGE="$WORK/userdata.img"
CURRENT_ROOT_UUID=
if [[ -s "$ROOTFS_IMAGE" ]]; then
	if CURRENT_ROOT_UUID=$(sparse_ext4_uuid "$ROOTFS_IMAGE" "$USERDATA_SIZE"); then
		:
	else
		printf 'Existing userdata image failed validation; rebuilding it.\n' >&2
	fi
fi

if [[ "$CURRENT_ROOT_UUID" == "$ROOT_UUID" ]]; then
	printf 'Using userdata image that matches the current rootfs and modules.\n'
	cp -- "$ROOTFS_IMAGE" "$ROOTFS_BUILD_IMAGE"
else
	printf '[2/5] Creating userdata from Arch rootfs and matching kernel modules\n'
	mkdir "$WORK/rootfs" "$WORK/modules"
	fakeroot -- bash -euo pipefail -c '
	rootfs_archive=$1
	modules_archive=$2
	rootfs_tree=$3
	modules_tree=$4
	raw_image=$5
	root_uuid=$6
	userdata_size=$7
	kernel_release=$8
	fix_dir=$9
	super_partuuid=${10}
	data_mount=${11}

	bsdtar -xpf "$rootfs_archive" -C "$rootfs_tree" --numeric-owner --same-owner
	bsdtar -xpf "$modules_archive" -C "$modules_tree" --numeric-owner --same-owner
	[[ -s "$modules_tree/lib/modules/$kernel_release/modules.dep" ]]
	rm -rf -- "$rootfs_tree/usr/lib/modules"
	mkdir -p "$rootfs_tree/usr/lib/modules"
	cp -a -- "$modules_tree/lib/modules/$kernel_release" "$rootfs_tree/usr/lib/modules/"

	# Apply local customizations in /etc so systemd upgrades cannot discard them.
	mkdir -p "$rootfs_tree/etc/sysctl.d" "$rootfs_tree/etc/modprobe.d" \
		"$rootfs_tree/etc/systemd/system/getty@.service.d"
	printf "kernel.printk = 1 4 1 7\n" \
		> "$rootfs_tree/etc/sysctl.d/local.conf"
	printf "options msm msm_dsc_stock_content=1\n" \
		> "$rootfs_tree/etc/modprobe.d/local.conf"
	cp -- "$fix_dir/getty.conf" \
		"$rootfs_tree/etc/systemd/system/getty@.service.d/override.conf"

	# Mount the raw OEM super partition as a plain ext4 data volume.
	if ! grep -Fq "PARTUUID=$super_partuuid" "$rootfs_tree/etc/fstab"; then
		printf "# OEM super partition reused as plain Linux data volume\nPARTUUID=%s\t%s\text4\tdefaults,noatime,nofail,x-systemd.device-timeout=10s\t0\t2\n" \
			"$super_partuuid" "$data_mount" >> "$rootfs_tree/etc/fstab"
	fi
	mkdir -p "$rootfs_tree$data_mount"

	# Install Qualcomm firmware squashed from the OEM modem partition.
	install -d "$rootfs_tree/usr/lib/firmware/qcom/sm8550/meizu"
	cp -- "$fix_dir/firmware/qcom/sm8550/meizu/"*.mbn \
		"$rootfs_tree/usr/lib/firmware/qcom/sm8550/meizu/"

	truncate -s "$userdata_size" "$raw_image"
	mke2fs -F -t ext4 -b 4096 -m 0 -L arch -U "$root_uuid" \
		-E lazy_itable_init=1,lazy_journal_init=1 \
		-d "$rootfs_tree" "$raw_image"
	' _ "$ARCH_ROOTFS" "$MODULES_ARCHIVE" "$WORK/rootfs" "$WORK/modules" \
		"$WORK/userdata.raw.img" "$ROOT_UUID" "$USERDATA_SIZE" "$KERNEL_RELEASE" "$SOURCE_DIR/userdata" \
		"$DATA_PARTUUID" "$DATA_MOUNT"
	e2fsck -fn "$WORK/userdata.raw.img"
	img2simg "$WORK/userdata.raw.img" "$ROOTFS_BUILD_IMAGE" 4096
	CURRENT_ROOT_UUID=$(sparse_ext4_uuid "$ROOTFS_BUILD_IMAGE" "$USERDATA_SIZE") \
		|| die "generated userdata sparse image failed validation"
	[[ "$CURRENT_ROOT_UUID" == "$ROOT_UUID" ]] \
		|| die "generated userdata UUID does not match the bootconfig"
fi

# The DT /chosen/bootargs is what the kernel actually parses on this device.
# It must point at the same userdata PARTUUID as the bootconfig and must never
# carry a filesystem UUID (early_lookup_bdev rejects root=UUID=).
dtc -q -I dtb -O dts -o "$WORK/kernel.dts" "$KERNEL_DTB"
grep -Fq "root=PARTUUID=$ROOT_PARTUUID" "$WORK/kernel.dts" \
	|| die "DTB chosen bootargs does not use userdata PARTUUID=$ROOT_PARTUUID"
! grep -Fq 'root=UUID=' "$WORK/kernel.dts" \
	|| die "DTB chosen bootargs still contains a stale root=UUID="

# ABL's ApplyOverlay (ufdt_overlay_do_fixups) requires /__symbols__ on the base
# DTB and /__fixups__ on the DTBO.  Our self-made DTBO references only one
# symbol, "spmi_bus", which mainline sm8550.dtsi already labels at
# /soc@0/spmi@c400000.  Compiling the kernel DTB with dtc -@ (DTC_FLAGS=-@)
# therefore emits the needed /__symbols__ natively: no OEM symbol table copy,
# no 1546 dummy /abl-symbols/ nodes.  Install the kernel-built DTB verbatim.
grep -Fq 'spmi_bus = "/soc@0/spmi@c400000";' "$WORK/kernel.dts" \
	|| die "kernel DTB lacks the spmi_bus symbol required by ABL"
install -m 0644 -- "$KERNEL_DTB" "$VENDOR_BOOT_DIR/dtb"

# init_boot carries the generic initramfs (standard boot v4 split): the init
# there reads root=PARTUUID=... from the kernel cmdline (vendor_boot cmdline +
# bootconfig), mounts userdata as ext4 and chroots into the real init.
OEM_BOOT_FORMAT=$(unpack_bootimg --boot_img "$OEM_BOOT" --out "$WORK/unpack-stage" --format=mkbootimg)
OEM_INIT_BOOT_FORMAT=$(unpack_bootimg --boot_img "$OEM_INIT_BOOT" --out "$WORK/unpack-stage" --format=mkbootimg)
OEM_BOOT_ROLLBACK_INDEX=$(avbtool info_image --image "$OEM_BOOT" \
	| sed -n 's/^Rollback Index: *//p')
OS_VERSION=$(sed -n 's/.*--os_version \([^ ]*\).*/\1/p' <<<"$OEM_BOOT_FORMAT")
OS_PATCH_LEVEL=$(sed -n 's/.*--os_patch_level \([^ ]*\).*/\1/p' <<<"$OEM_BOOT_FORMAT")
[[ -n "$OS_VERSION" && -n "$OS_PATCH_LEVEL" ]] \
	|| die "could not read OS version metadata from the OEM boot image"
[[ "$OEM_BOOT_ROLLBACK_INDEX" =~ ^[0-9]+$ ]] \
	|| die "could not read rollback index from the OEM boot image"
[[ "$OEM_INIT_BOOT_FORMAT" == "$OEM_BOOT_FORMAT" ]] \
	|| die "OEM boot and init_boot mkbootimg parameters unexpectedly differ"

printf '[3/5] Building boot.img with OEM header parameters\n'
: > "$WORK/empty-ramdisk"
mkbootimg --header_version 4 --pagesize 4096 \
	--os_version "$OS_VERSION" --os_patch_level "$OS_PATCH_LEVEL" \
	--kernel "$KERNEL_IMAGE" --ramdisk "$WORK/empty-ramdisk" --cmdline '' \
	-o "$WORK/boot.img"
avbtool add_hash_footer --image "$WORK/boot.img" \
	--partition_size "$BOOT_SIZE" --partition_name boot \
	--algorithm SHA256_RSA4096 --key "$AVB_KEY" \
	--rollback_index "$OEM_BOOT_ROLLBACK_INDEX" --rollback_index_location 3

printf '[4/5] Building init_boot, vendor_boot, DTBO, and vbmeta\n'
# Generic ramdisk for init_boot: minimal initramfs with our static /init.
rm -rf "$WORK/initramfs"
mkdir -p "$WORK/initramfs"
aarch64-linux-gnu-gcc -O2 -static -Wall -Wno-format-truncation \
	-o "$WORK/initramfs/init" "$INIT_SOURCE"
chmod 0755 "$WORK/initramfs/init"
# Only /init goes into the ramdisk: init.c creates its own /proc /sys /dev /mnt /tmp
# before mounting, so no directory entries or other paths are shipped.
( cd "$WORK/initramfs" && printf 'init\0' | cpio --null -o -H newc \
	--owner=0:0 --quiet | zstd -19 -q -c > "$WORK/initramfs.cpio.zst" )
[[ -s "$WORK/initramfs.cpio.zst" ]] \
	|| die "failed to build init_boot initramfs"
mkbootimg --header_version 4 --pagesize 4096 \
	--os_version "$OS_VERSION" --os_patch_level "$OS_PATCH_LEVEL" \
	--ramdisk "$WORK/initramfs.cpio.zst" --cmdline '' \
	-o "$WORK/init_boot.img"
avbtool add_hash_footer --image "$WORK/init_boot.img" \
	--partition_size "$INIT_BOOT_SIZE" --partition_name init_boot \
	--algorithm NONE

VENDOR_BOOT_FORMAT=$(unpack_bootimg --boot_img "$OEM_VENDOR_BOOT" --out "$WORK/unpack-stage" --format=mkbootimg)

# vendor_boot payload is taken verbatim from build/vendor_boot/, which holds the
# files currently present in the phone's vendor_boot_a partition:
#   dtb        mainline kernel DTB built with dtc -@ (native /__symbols__),
#              installed verbatim into source/vendor_boot/dtb by this script
#   bootconfig OEM bootconfig with kernel.root=PARTUUID=... for userdata
#   cmdline    vendor command line (OEM + console/earlycon/root=PARTUUID/rootwait)
# No vendor ramdisk: mainline does not use the OEM Android ramdisk.
cp -- "$VENDOR_BOOT_DIR/bootconfig" "$WORK/vendor-bootconfig"
CMDLINE=$(tr -d '\r\n' < "$VENDOR_BOOT_DIR/cmdline")
[[ -n "$CMDLINE" ]] || die "vendor_boot/cmdline is empty"
[[ $(head -c 4 "$VENDOR_BOOT_DIR/dtb" | od -An -tx1 | tr -d ' \n') == d00dfeed ]] \
	|| die "vendor_boot/dtb is not a flattened device tree"
grep -Fq "root=PARTUUID=$ROOT_PARTUUID" <<<"$CMDLINE" \
	|| die "vendor_boot/cmdline does not carry root=PARTUUID=$ROOT_PARTUUID"
! grep -Fq 'root=UUID=' <<<"$CMDLINE" \
	|| die "vendor_boot/cmdline carries a stale root=UUID="
grep -Fq "PARTUUID=$ROOT_PARTUUID" "$WORK/vendor-bootconfig" \
	|| die "vendor_boot/bootconfig does not provide the userdata PARTUUID"
# USB serial debug builds append the diagnostic console to the stored cmdline
if [[ "$USB_SERIAL_DEBUG" -eq 1 ]]; then
	FINAL_CMDLINE="$CMDLINE $SPOOF_EXTRA"
else
	FINAL_CMDLINE="$CMDLINE"
fi
[[ ${#FINAL_CMDLINE} -lt 2048 ]] || die "vendor cmdline overflow"

mkdir "$WORK/host-tools"
make -s -C "$KERNEL_SRC/tools/bootconfig" OUTPUT="$WORK/host-tools/"
dd if=/dev/zero of="$WORK/bootconfig-test.img" bs=4096 count=1 status=none
"$WORK/host-tools/bootconfig" -a "$WORK/vendor-bootconfig" \
	"$WORK/bootconfig-test.img"
"$WORK/host-tools/bootconfig" -l "$WORK/bootconfig-test.img" \
	> "$WORK/vendor-bootconfig.list"
grep -Fq "kernel.root = \"PARTUUID=$ROOT_PARTUUID\"" "$WORK/vendor-bootconfig.list" \
	|| die "bootconfig parser did not preserve the userdata root parameter"
grep -Fq 'kernel.rootwait = "1"' "$WORK/vendor-bootconfig.list" \
	|| die "bootconfig parser did not preserve rootwait"
if [[ "$USB_SERIAL_DEBUG" -eq 1 ]]; then
	grep -Fq 'console=ttyGS0,115200n8' <<<"$FINAL_CMDLINE" \
		|| die "vendor cmdline does not carry the USB serial console"
fi

mkbootimg --vendor_boot "$WORK/vendor_boot.img" \
	--header_version 4 --pagesize 4096 --base 0 \
	--kernel_offset 0x8000 --ramdisk_offset 0x01000000 \
	--tags_offset 0x00000100 --dtb_offset 0x01f00000 \
	--vendor_cmdline "$FINAL_CMDLINE" --dtb "$VENDOR_BOOT_DIR/dtb" \
	--vendor_bootconfig "$WORK/vendor-bootconfig"

avbtool add_hash_footer --image "$WORK/vendor_boot.img" \
	--partition_size "$VENDOR_BOOT_SIZE" --partition_name vendor_boot \
	--algorithm NONE

# ABL-validated self-made DTBO (2026-12-18): dtbo.dts is an overlay template
# (/plugin/ + fragment@0 targeting &spmi_bus, so dtc -@ emits __fixups__ with a
# resolvable symbol; ABL's ufdt_overlay_do_fixups rejects DTBO entries lacking
# a legal overlay).  For each of the 10 OEM meizu,board-id cards, fill in the
# OEM model / meizu,chip-version / board-id, compile on the fly with dtc -@ and
# pack the table.
python3 - "$WORK" "$DTBO_SOURCE" "$OEM_DIR/dtbo_a.img" "$WORK/dtbo-table.img" "$DTBO_SIZE" <<'PY'
import struct
import subprocess
import sys
from pathlib import Path

work, tpl_path, oem_path, output, part_size = sys.argv[1:6]
part_size = int(part_size)
magic = 0xD7B7AB1E
header_size = 32
entry_size = 32
page_size = 4096


def be32(d, o):
    return struct.unpack_from(">I", d, o)[0]


def al(x, a):
    return (x + a - 1) // a * a


def fdt_find_prop(dtb, name):
    if len(dtb) < 40 or be32(dtb, 0) != 0xD00DFEED:
        return None
    o_struct, o_str, sz_str = be32(dtb, 8), be32(dtb, 12), be32(dtb, 32)
    strs = dtb[o_str:o_str + sz_str]
    o = o_struct
    while o + 4 <= len(dtb):
        tag = be32(dtb, o)
        o += 4
        if tag == 1:
            e = dtb.find(b"\x00", o)
            o = al(e + 1, 4)
        elif tag in (2, 4):
            pass
        elif tag == 3:
            ln, no = be32(dtb, o), be32(dtb, o + 4)
            o += 8
            e = strs.find(b"\x00", no)
            nm = strs[no:e] if e > no else b""
            if nm == name.encode():
                return (o, ln)
            o = al(o + ln, 4)
        else:
            break
    return None


def fdt_read_str(dtb, name):
    r = fdt_find_prop(dtb, name)
    if not r:
        return None
    return bytes(dtb[r[0]:r[0] + r[1]]).split(b"\x00")[0].decode()


oem = Path(oem_path).read_bytes()
om, ot, ohs, oes, oec, oeo, opsz, _ = [be32(oem, i * 4) for i in range(8)]
if om != magic or oec == 0:
    raise SystemExit("OEM dtbo is invalid")
template = Path(tpl_path).read_text()
for ph in ("@MODEL@", "@CHIP@", "@BOARD0@", "@BOARD1@"):
    if ph not in template:
        raise SystemExit("dtbo.dts template lacks placeholder %s" % ph)

entry_dir = Path(work) / "dtbo-entries"
entry_dir.mkdir(parents=True, exist_ok=True)
payloads = []
boards = []
for i in range(oec):
    o = oeo + i * oes
    f = [be32(oem, o + j * 4) for j in range(8)]
    card = oem[f[1]:f[1] + f[0]]
    pr = fdt_find_prop(card, "meizu,board-id")
    if not pr or pr[1] != 8:
        raise SystemExit("OEM dtbo entry %d lacks meizu,board-id" % i)
    b0, b1 = be32(card, pr[0]), be32(card, pr[0] + 4)
    model = fdt_read_str(card, "model")
    chip = fdt_read_str(card, "meizu,chip-version")
    if not model or chip is None:
        raise SystemExit("OEM dtbo entry %d lacks model/chip-version" % i)
    boards.append([b0, b1])
    dts = (template.replace("@MODEL@", model).replace("@CHIP@", chip)
           .replace("@BOARD0@", str(b0)).replace("@BOARD1@", str(b1)))
    src = entry_dir / ("entry%d.dts" % i)
    dst = entry_dir / ("entry%d.dtb" % i)
    src.write_text(dts)
    subprocess.run(["dtc", "-q", "-@", "-I", "dts", "-O", "dtb",
                    "-o", str(dst), str(src)], check=True)
    dt = dst.read_bytes()
    if len(dt) < 40 or be32(dt, 0) != 0xD00DFEED:
        raise SystemExit("DTBO entry %d is not a valid flattened device tree" % i)
    if b"__fixups__" not in dt or b"spmi_bus" not in dt:
        raise SystemExit("DTBO entry %d lacks __fixups__/spmi_bus overlay" % i)
    pr2 = fdt_find_prop(dt, "meizu,board-id")
    if not pr2 or (be32(dt, pr2[0]), be32(dt, pr2[0] + 4)) != (b0, b1):
        raise SystemExit("DTBO entry %d board-id mismatch after compile" % i)
    payloads.append(dt)

body = bytearray(header_size + entry_size * len(payloads))
offsets = []
for dt in payloads:
    offsets.append(len(body))
    body += dt
    body += b"\x00" * (al(len(body), page_size) - len(body))
total_size = len(body)
if total_size > part_size:
    raise SystemExit("generated DTBO table exceeds the dtbo partition size")
struct.pack_into(">8I", body, 0, magic, total_size, header_size, entry_size,
                 len(payloads), header_size, page_size, 0)
for i, off in enumerate(offsets):
    struct.pack_into(">8I", body, header_size + i * entry_size,
                     len(payloads[i]), off, 0, 0, 0, 0, 0, 0)
Path(output).write_bytes(body)
print("  dtbo entries=%d dtb_size=%d total_size=%d" %
      (len(payloads), len(payloads[0]), total_size))
PY
DTBO_SALT=$(sha256sum "$WORK/dtbo-entries/entry0.dtb" | cut -d' ' -f1)
avbtool add_hash_footer --image "$WORK/dtbo-table.img" \
	--partition_size "$DTBO_SIZE" --partition_name dtbo --algorithm NONE \
	--salt "$DTBO_SALT"
mv -- "$WORK/dtbo-table.img" "$WORK/dtbo.img"

avbtool extract_public_key --key "$AVB_KEY" \
	--output "$WORK/boot.avbpubkey"

avbtool make_vbmeta_image --output "$WORK/vbmeta.img" \
	--padding_size 65536 --flags 3 \
	--chain_partition "boot:3:$WORK/boot.avbpubkey" \
	--include_descriptors_from_image "$WORK/dtbo.img" \
	--include_descriptors_from_image "$WORK/init_boot.img" \
	--include_descriptors_from_image "$WORK/vendor_boot.img"

[[ $(stat -c '%s' "$WORK/boot.img") -eq "$BOOT_SIZE" ]] \
	|| die "boot image does not match its partition size"
[[ $(stat -c '%s' "$WORK/init_boot.img") -eq "$INIT_BOOT_SIZE" ]] \
	|| die "init_boot image does not match its partition size"
[[ $(stat -c '%s' "$WORK/vendor_boot.img") -eq "$VENDOR_BOOT_SIZE" ]] \
	|| die "vendor_boot image does not match its partition size"
[[ $(stat -c '%s' "$WORK/dtbo.img") -eq "$DTBO_SIZE" ]] \
	|| die "dtbo image does not match its partition size"
[[ $(stat -c '%s' "$WORK/vbmeta.img") -eq 65536 ]] \
	|| die "vbmeta image is not 64 KiB"

mkdir "$WORK/verify"
ln -s "$WORK/boot.img" "$WORK/verify/boot.img"
ln -s "$WORK/dtbo.img" "$WORK/verify/dtbo.img"
ln -s "$WORK/init_boot.img" "$WORK/verify/init_boot.img"
ln -s "$WORK/vendor_boot.img" "$WORK/verify/vendor_boot.img"
ln -s "$WORK/vbmeta.img" "$WORK/verify/vbmeta.img"
(
	cd "$WORK/verify"
	avbtool verify_image --image vbmeta.img --follow_chain_partitions
)

unpack_bootimg --boot_img "$WORK/boot.img" \
	--out "$WORK/check-boot" > "$WORK/boot-check.txt"
grep -q 'ramdisk size: 0' "$WORK/boot-check.txt" \
	|| die "boot image must be kernel-only like the OEM image"
BOOT_FORMAT=$(unpack_bootimg --boot_img "$WORK/boot.img" --out "$WORK/unpack-stage" --format=mkbootimg)
[[ "$BOOT_FORMAT" == "$OEM_BOOT_FORMAT" ]] \
	|| die "boot mkbootimg parameters differ from the OEM image"

unpack_bootimg --boot_img "$WORK/init_boot.img" \
	--out "$WORK/check-init-boot" > "$WORK/init-boot-check.txt"
[[ -s "$WORK/check-init-boot/ramdisk" ]] \
	|| die "init_boot must carry the generic initramfs"
rm -rf "$WORK/check-initramfs"
mkdir -p "$WORK/check-initramfs"
( cd "$WORK/check-initramfs" && zstd -dcq "$WORK/check-init-boot/ramdisk" | \
	cpio -idmu --quiet )
[[ -s "$WORK/check-initramfs/init" ]] \
	|| die "init_boot initramfs does not contain /init"
[[ $(cd "$WORK/check-initramfs" && find . -mindepth 1 | wc -l) -eq 1 ]] \
	|| die "init_boot initramfs must contain only /init"
grep -q 'ramdisk size: 0' "$WORK/init-boot-check.txt" \
	&& die "init_boot ramdisk unexpectedly empty"

unpack_bootimg --boot_img "$WORK/vendor_boot.img" \
	--out "$WORK/check-vendor-boot" > "$WORK/vendor-boot-check.txt"
grep -q 'vendor ramdisk total size: 0' "$WORK/vendor-boot-check.txt" \
	|| die "vendor_boot must not carry a vendor ramdisk"
[[ ! -e "$WORK/check-vendor-boot/vendor_ramdisk00" ]] \
	|| die "vendor_boot still contains a vendor ramdisk"
cmp -s "$VENDOR_BOOT_DIR/dtb" "$WORK/check-vendor-boot/dtb" \
	|| die "mainline DTB readback does not match the source"
cmp -s "$WORK/vendor-bootconfig" "$WORK/check-vendor-boot/bootconfig" \
	|| die "vendor bootconfig readback does not match"
VENDOR_ARCH_FORMAT=$(unpack_bootimg --boot_img "$WORK/vendor_boot.img" \
	--out "$WORK/unpack-stage" --format=mkbootimg)
VENDOR_NO_RAMDISK_FORMAT="${VENDOR_BOOT_FORMAT% --ramdisk_type *}"
VENDOR_EXPECT_FORMAT=$(sed "s|--vendor_cmdline '.*' --board|--vendor_cmdline '$FINAL_CMDLINE' --board|" <<<"$VENDOR_NO_RAMDISK_FORMAT")
[[ "$VENDOR_ARCH_FORMAT" == "$VENDOR_EXPECT_FORMAT" ]] \
	|| die "vendor_boot mkbootimg parameters differ from the OEM image"
VENDOR_ARCH_CMDLINE=$(sed -n \
	"s/.*--vendor_cmdline '\\(.*\\)' --board.*/\\1/p" <<<"$VENDOR_ARCH_FORMAT")
[[ "$VENDOR_ARCH_CMDLINE" == "$FINAL_CMDLINE" ]] \
	|| die "vendor command line differs from OEM plus spoof parameters"
grep -Fq "kernel.root = \"PARTUUID=$ROOT_PARTUUID\"" "$WORK/vendor-bootconfig.list" \
	|| die "vendor bootconfig does not provide the userdata root"
grep -Fq 'kernel.rootwait = "1"' "$WORK/vendor-bootconfig.list" \
	|| die "vendor bootconfig does not provide rootwait"

printf '[5/5] Applying ABL contract spoofing and installing the flash package\n'
python3 - "$WORK" "$OEM_DIR/dtbo_a.img" "$WORK/spoof" "$FINAL_CMDLINE" "$DTBO_SIZE" <<'PY'
import os
import shutil
import struct
import sys

work, oem_dtbo_path, out_dir, expect_cmdline, dtbo_size = sys.argv[1:6]


def be32(d, o):
    return struct.unpack_from('>I', d, o)[0]


def le32(d, o):
    return struct.unpack_from('<I', d, o)[0]


def al(x, a):
    return (x + a - 1) // a * a


def fdt_find_prop(dtb, name):
    """Return (value_offset, value_len) for a property in an FDT blob, or None."""
    if len(dtb) < 40 or be32(dtb, 0) != 0xD00DFEED:
        return None
    o_struct, o_str, sz_str = be32(dtb, 8), be32(dtb, 12), be32(dtb, 32)
    strs = dtb[o_str:o_str + sz_str]
    o = o_struct
    while o + 4 <= len(dtb):
        tag = be32(dtb, o)
        o += 4
        if tag == 1:
            e = dtb.find(b'\x00', o)
            o = al(e + 1, 4)
        elif tag in (2, 4):
            pass
        elif tag == 3:
            ln, no = be32(dtb, o), be32(dtb, o + 4)
            o += 8
            e = strs.find(b'\x00', no)
            nm = strs[no:e] if e > no else b''
            if nm == name.encode():
                return (o, ln)
            o = al(o + ln, 4)
        else:
            break
    return None


def read_footer(img):
    ft = img[-64:]
    assert ft[:4] == b'AVBf', 'no AVB footer'
    _, _, orig, vbo, vbs = struct.unpack_from('>IIQQQ', ft, 4)
    return dict(orig=orig, vbmeta_off=vbo, vbmeta_size=vbs, raw=ft)


def verify(dst_vb, dst_dtbo, orig_dtbo, expect_cmdline, partition_size):
    vb = open(dst_vb, 'rb').read()
    got = bytes(vb[28:28 + 2048]).split(b'\x00', 1)[0].decode('ascii')
    assert got == expect_cmdline, 'cmdline readback mismatch'
    assert le32(vb, 8) == 4, 'vendor_boot header_version is not 4'
    assert le32(vb, 2096) == 2128, 'vendor_boot header_size is not 2128'
    assert le32(vb, 2100) > 0 and le32(vb, 2124) > 0, 'vendor_boot dtb/bootconfig empty'
    assert vb[-64:-60] == b'AVBf', 'vendor_boot AVB footer missing'

    dt = open(dst_dtbo, 'rb').read()
    assert len(dt) == partition_size, 'dtbo partition size changed'
    m, total, hs, es, ec, eo, psz, _ = [be32(dt, i * 4) for i in range(8)]
    assert m == 0xD7B7AB1E, 'dtbo magic mismatch'
    assert ec == 10, 'dtbo entry_count is %d, expected 10' % ec
    assert dt[-64:-60] == b'AVBf', 'dtbo AVB footer missing'
    f = read_footer(dt)
    assert f['orig'] == al(total, psz), 'dtbo footer original_image_size mismatch'
    got_boards = []
    for i in range(ec):
        o = eo + i * es
        e = [be32(dt, o + j * 4) for j in range(8)]
        card = dt[e[1]:e[1] + e[0]]
        pr = fdt_find_prop(card, 'meizu,board-id')
        assert pr and pr[1] == 8, 'dtbo entry %d lacks meizu,board-id' % i
        assert b'__fixups__' in card, 'dtbo entry %d lacks __fixups__' % i
        got_boards.append([be32(card, pr[0]), be32(card, pr[0] + 4)])
    om, ot, ohs, oes, oec, oeo, opsz, _ = [be32(orig_dtbo, i * 4) for i in range(8)]
    want_boards = []
    for i in range(oec):
        o = oeo + i * oes
        e = [be32(orig_dtbo, o + j * 4) for j in range(8)]
        dtb = orig_dtbo[e[1]:e[1] + e[0]]
        pr = fdt_find_prop(dtb, 'meizu,board-id')
        want_boards.append([be32(dtb, pr[0]), be32(dtb, pr[0] + 4)] if pr else [0, 0])
    assert got_boards == want_boards, 'dtbo board-id list differs from OEM'
    print('  cmdline : %r' % got)
    print('  dtbo entries=%d total_size=%d image_size=%d dtb_size=%d' %
          (ec, total, f['orig'], len(card)))
    print('  dtbo board-ids : %s' %
          ' '.join('<%s>' % ' '.join(hex(x) for x in b) for b in got_boards))


os.makedirs(out_dir, exist_ok=True)
for name in ('boot.img', 'init_boot.img', 'dtbo.img', 'vendor_boot.img', 'vbmeta.img'):
    shutil.copyfile(os.path.join(work, name), os.path.join(out_dir, name))
orig_dtbo = open(oem_dtbo_path, 'rb').read()
verify(os.path.join(out_dir, 'vendor_boot.img'),
       os.path.join(out_dir, 'dtbo.img'), orig_dtbo, expect_cmdline, int(dtbo_size))
print('  final cmdline: %r' % expect_cmdline)
print('  spoof package verified in %s' % out_dir)
PY

rm -rf -- "$SPOOF_DIR"
mv -- "$WORK/spoof" "$SPOOF_DIR"
if [[ -s "$ROOTFS_BUILD_IMAGE" ]]; then
	mv -- "$ROOTFS_BUILD_IMAGE" "$ROOTFS_IMAGE"
fi
(
	cd "$SPOOF_DIR"
	avbtool verify_image --image vbmeta.img --follow_chain_partitions
)
SPOOF_SUBDIR=$(basename -- "$SPOOF_DIR")
(
	cd "$WORKSPACE"
	sha256sum "$SPOOF_SUBDIR"/*.img > "$WORK/$CHECKSUM_FILENAME"
)
mv -- "$WORK/$CHECKSUM_FILENAME" "$WORKSPACE/$CHECKSUM_FILENAME"

printf '[verify] Running post-build verification\n'
"$WORKSPACE/verify.sh" "$SPOOF_DIR" "$KERNEL_SRC" "$WORKSPACE/$CHECKSUM_FILENAME"

cat "$WORKSPACE/$CHECKSUM_FILENAME"
printf '\nBuilt, spoofed, and verified the flash package in %s\n' "$SPOOF_DIR"
