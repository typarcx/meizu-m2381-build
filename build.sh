#!/usr/bin/env bash
set -euo pipefail

BASE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
WORKSPACE="$BASE_DIR"
SOURCE_DIR="$WORKSPACE/source"
OEM_DIR="${OEM_DIR:-$(dirname -- "$WORKSPACE")/原厂}"
KERNEL_SRC="${KERNEL_SRC:-$(dirname -- "$WORKSPACE")/m2381-linux}"
KERNEL_DEFCONFIG="$KERNEL_SRC/arch/arm64/configs/m2381_defconfig"
KERNEL_CONFIG="$KERNEL_SRC/.config"
KERNEL_IMAGE="$KERNEL_SRC/arch/arm64/boot/Image"
KERNEL_DTB="$KERNEL_SRC/arch/arm64/boot/dts/qcom/sm8550-meizu-m2381.dtb"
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

# Root filesystem location is decoupled from rootfs contents: the boot images
# use the GPT partition GUID of userdata (sda22, 225 GiB), which never changes
# across rootfs rebuilds.  build.sh substitutes it for the root=PARTUUID=
# @ROOT_PARTUUID@ placeholder in the kernel DTB /chosen/bootargs and the
# vendor_boot cmdline/bootconfig; init_boot's /init resolves the PARTUUID
# itself by scanning the GPT.  The content-derived ext4 UUID (ROOT_UUID) is
# kept only as an image identity/cache key, not as the boot root=.
ROOT_PARTUUID="2ecf7789-537d-16df-f8f0-dbba2d080798"
ROOT_PARTUUID_TOKEN="@ROOT_PARTUUID@"

# Partition layout: the 225 GiB OEM userdata partition (sda22) is formatted as
# the ext4 root filesystem holding the entire Linux userspace (including /home,
# /var and /root).  The OEM super partition (sda17) is not used.

# Kernel modules are shipped the Arch way: a local pacman package that owns
# /usr/lib/modules/<release>.  The rootfs image installs it at build time
# (replacing the stock linux-aarch64), so the image stays pacman-consistent and
# a later kernel update on the device is `pacman -U` of the new package instead
# of rewriting userdata.
MODULES_PKGNAME="linux-m2381"
MODULES_PKGREL=1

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
	DIST_EXTRA='console=ttyGS0,115200n8 loglevel=7 ignore_loglevel rootwait'
	DIST_DIR="$WORKSPACE/dist-debug"
else
	DIST_EXTRA='console=ttyMSM0,115200n8 earlycon loglevel=7 ignore_loglevel rootwait'
	DIST_DIR="$WORKSPACE/dist"
fi
ROOTFS_IMAGE="$DIST_DIR/userdata.img"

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
import os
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
        raise SystemExit("sparse ext4 image must be Android sparse ext4 with 4 KiB blocks")
    if blocks * block_size != expected_size:
        raise SystemExit("sparse ext4 image does not match the expected partition size")

    image_size = os.path.getsize(path)
    image.seek(file_header_size)
    first_block = None
    out_block = 0
    for _ in range(chunks):
        chunk_header = image.read(chunk_header_size)
        if len(chunk_header) != chunk_header_size:
            raise SystemExit("truncated Android sparse chunk header")
        # chunk_sz is the output block count; total_sz counts all bytes of
        # the chunk including this 12-byte header.
        chunk_type, _, chunk_blocks, chunk_total = struct.unpack_from(
            "<HHII", chunk_header
        )
        if chunk_total < chunk_header_size:
            raise SystemExit("invalid Android sparse chunk total size")
        payload = chunk_total - chunk_header_size
        if chunk_type == 0xCAC1:  # RAW
            if payload != chunk_blocks * block_size:
                raise SystemExit("invalid RAW chunk payload size")
        elif chunk_type == 0xCAC2:  # FILL
            if payload != 4:
                raise SystemExit("invalid FILL chunk payload size")
        elif chunk_type == 0xCAC3:  # DON'T CARE
            if payload != 0:
                raise SystemExit("invalid DON'T CARE chunk payload size")
        elif chunk_type == 0xCAC4:  # CRC32
            if payload != 4:
                raise SystemExit("invalid CRC32 chunk payload size")
            chunk_blocks = 0
        else:
            raise SystemExit(f"unsupported sparse chunk type: {chunk_type:#x}")
        if chunk_blocks and out_block + chunk_blocks > blocks:
            raise SystemExit("sparse chunks exceed image block count")
        if payload > image_size - image.tell():
            raise SystemExit("truncated Android sparse chunk payload")
        if out_block == 0 and chunk_blocks:
            if chunk_type == 0xCAC1:
                first_block = image.read(block_size)
                consumed = block_size
            elif chunk_type == 0xCAC2:
                pattern = image.read(4)
                first_block = (pattern * (block_size // 4))[:block_size]
                consumed = 4
            else:
                first_block = bytes(block_size)
                consumed = 0
            image.seek(payload - consumed, 1)
        else:
            image.seek(payload, 1)
        out_block += chunk_blocks
    if out_block != blocks:
        raise SystemExit("sparse chunks do not cover the whole partition")

if first_block is None or first_block[1024 + 0x38:1024 + 0x3A] != b"\x53\xef":
    raise SystemExit("sparse ext4 image does not contain an ext4 superblock")
root_uuid = uuid.UUID(bytes=first_block[1024 + 0x68:1024 + 0x78])
if root_uuid.int == 0:
    raise SystemExit("ext4 UUID is empty")
print(root_uuid)
PY
}

make_sparse_ext4() {
	python3 - "$1" "$2" "$3" <<'PY'
import os
import struct
import sys

BS = 4096
RAW = 0xCAC1
DONTCARE = 0xCAC3

raw_path, out_path, total_size = sys.argv[1], sys.argv[2], int(sys.argv[3])
total_blocks = total_size // BS


def read_block(f, blk):
    f.seek(blk * BS)
    data = f.read(BS)
    if len(data) != BS:
        data += b"\0" * (BS - len(data))
    return data


def is_power_of(n, base):
    while n % base == 0 and n > 1:
        n //= base
    return n == 1


def parse_ext4(f):
    sb = read_block(f, 0)[1024:2048]
    if struct.unpack_from("<H", sb, 56)[0] != 0xEF53:
        raise SystemExit("not an ext4 filesystem")
    blocks_lo = struct.unpack_from("<I", sb, 4)[0]
    first_data_block = struct.unpack_from("<I", sb, 20)[0]
    log_bs = struct.unpack_from("<I", sb, 24)[0]
    if (1 << (10 + log_bs)) != BS:
        raise SystemExit("unexpected block size")
    bpg = struct.unpack_from("<I", sb, 32)[0]
    ipg = struct.unpack_from("<I", sb, 40)[0]
    inode_size = struct.unpack_from("<H", sb, 88)[0]
    incompat = struct.unpack_from("<I", sb, 96)[0]
    desc_size = struct.unpack_from("<H", sb, 254)[0] if (incompat & 0x80) else 32
    if desc_size < 32:
        desc_size = 32
    blocks_hi = struct.unpack_from("<I", sb, 0x150)[0] if (incompat & 0x80) else 0
    blocks_count = blocks_lo | (blocks_hi << 32)
    reserved_gdt = struct.unpack_from("<H", sb, 206)[0]
    sparse_super = bool(struct.unpack_from("<I", sb, 100)[0] & 0x1)
    gdt_start = first_data_block + 1
    ngroups = (blocks_count - first_data_block + bpg - 1) // bpg
    gdt_blocks = (ngroups * desc_size + BS - 1) // BS
    return {
        "blocks_count": blocks_count, "bpg": bpg, "ipg": ipg,
        "inode_size": inode_size, "desc_size": desc_size, "ngroups": ngroups,
        "gdt_start": gdt_start, "gdt_blocks": gdt_blocks,
        "reserved_gdt": reserved_gdt, "sparse_super": sparse_super,
    }


def build_meta(f, info):
    blocks_count = info["blocks_count"]
    meta = bytearray(blocks_count)
    head = info["gdt_start"] + info["gdt_blocks"] + info["reserved_gdt"]
    meta[0:head] = b"\x01" * head
    gdt = os.pread(f.fileno(), info["gdt_blocks"] * BS,
                   info["gdt_start"] * BS)
    itable_blocks = (info["ipg"] * info["inode_size"] + BS - 1) // BS
    bpg = info["bpg"]
    for g in range(info["ngroups"]):
        d = gdt[g * info["desc_size"]:(g + 1) * info["desc_size"]]
        bbm, ibm, it = struct.unpack_from("<III", d, 0)
        flags = struct.unpack_from("<H", d, 18)[0]
        if info["desc_size"] >= 64:
            bbm |= struct.unpack_from("<I", d, 32)[0] << 32
            ibm |= struct.unpack_from("<I", d, 36)[0] << 32
            it |= struct.unpack_from("<I", d, 40)[0] << 32
        for blk in [bbm, ibm] + list(range(it, min(it + itable_blocks,
                                                    blocks_count))):
            if 0 <= blk < blocks_count:
                meta[blk] = 1
        if g != 0 and info["sparse_super"]:
            if g == 1 or is_power_of(g, 3) or is_power_of(g, 5) or \
                    is_power_of(g, 7):
                gstart = g * bpg
                n = 1 + info["gdt_blocks"] + info["reserved_gdt"]
                for blk in range(gstart, min(gstart + n, blocks_count)):
                    meta[blk] = 1
        if not (flags & 0x2):
            bm = os.pread(f.fileno(), BS, bbm * BS)
            gstart = g * bpg
            limit = min(bpg, blocks_count - gstart)
            for bi, byte in enumerate(bm):
                if not byte:
                    continue
                base = bi * 8
                if base >= limit:
                    break
                for bit in range(8):
                    if byte & (1 << bit):
                        blk = gstart + base + bit
                        if blk < blocks_count:
                            meta[blk] = 1
    return meta


with open(raw_path, "rb") as f:
    info = parse_ext4(f)
    if info["blocks_count"] > total_blocks:
        raise SystemExit("ext4 blocks exceed partition size")
    meta = build_meta(f, info)
    if len(meta) < total_blocks:
        meta.extend(b"\0" * (total_blocks - len(meta)))
    with open(out_path, "wb") as out:
        out.write(b"\0" * 28)
        pos = 0
        chunks = 0
        while pos < total_blocks:
            if not meta[pos]:
                nxt = meta.find(b"\x01", pos, total_blocks)
                if nxt < 0:
                    nxt = total_blocks
                out.write(struct.pack("<HHII", DONTCARE, 0, nxt - pos, 12))
                chunks += 1
                pos = nxt
                continue
            end = pos
            cap = min(total_blocks, pos + 4096)
            while end < cap and meta[end]:
                end += 1
            n = end - pos
            f.seek(pos * BS)
            remaining = n * BS
            out.write(struct.pack("<HHII", RAW, 0, n, 12 + remaining))
            while remaining:
                data = f.read(min(remaining, 8 * 1024 * 1024))
                if not data:
                    raise SystemExit("unexpected EOF while reading raw image")
                out.write(data)
                remaining -= len(data)
            chunks += 1
            pos = end
        if pos != total_blocks:
            raise SystemExit("sparse block accounting mismatch")
        out.seek(0)
        out.write(struct.pack("<IHHHHIIII", 0xED26FF3A, 1, 0, 28, 12, BS,
                              total_blocks, chunks, 0))
print("  sparse image written (%d chunks)" % chunks)
PY
}

for cmd in aarch64-linux-gnu-gcc avbtool bsdtar clang cpio debugfs dtc e2fsck fakeroot git \
	img2simg ld.lld llvm-ar llvm-nm llvm-objcopy llvm-objdump llvm-readelf llvm-strip \
	make mkbootimg mke2fs nproc pacman python3 sha256sum sort tar \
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
# The kernel release comes from git describe; uncommitted tracked changes would
# append a -dirty suffix.  Refuse to build a dirty tree so every package carries
# a clean 7.3.0-g<commit> release.
[[ -z "$(git -C "$KERNEL_SRC" status --porcelain --untracked-files=no)" ]] \
	|| die "kernel source tree has uncommitted changes; commit them so KERNEL_RELEASE has no -dirty suffix"

# Regenerate .config from the versioned defconfig so the build depends only on
# committed content, not on an untracked local .config.  .config is gitignored,
# so regenerating it does not dirty the tracked tree.
[[ -s "$KERNEL_DEFCONFIG" ]] \
	|| die "kernel defconfig missing or empty: $KERNEL_DEFCONFIG"
make -s -C "$KERNEL_SRC" ARCH=arm64 LLVM=1 KCONFIG_CONFIG="$KERNEL_CONFIG" m2381_defconfig
[[ -s "$KERNEL_CONFIG" ]] \
	|| die "failed to generate .config from $KERNEL_DEFCONFIG"

for path in "$ARCH_ROOTFS" "$ARCH_ROOTFS.sig" "$MODULES_ARCHIVE" \
	"$DTBO_SOURCE" "$INIT_SOURCE" "$OEM_DIR/rawprogram0.xml" "$OEM_BOOT" "$OEM_INIT_BOOT" \
	"$OEM_VENDOR_BOOT" "$AVB_KEY" \
	"$VENDOR_BOOT_DIR/bootconfig" "$VENDOR_BOOT_DIR/cmdline" \
	"$SOURCE_DIR/userdata/root/.ssh/authorized_keys"; do
	[[ -s "$path" ]] || die "required input missing or empty: $path"
done
for path in "$SOURCE_DIR/userdata/firmware/qcom/sm8550/meizu/"*.mbn \
	"$SOURCE_DIR/userdata/firmware/qcom/a740_sqe.fw" \
	"$SOURCE_DIR/userdata/firmware/qcom/gmu_gen70200.bin" \
	"$SOURCE_DIR/userdata/firmware/qcom/sm8550/a740_zap.mbn" \
	"$SOURCE_DIR/userdata/firmware/qcom/vpu/vpu30_4v.mbn"; do
	[[ -s "$path" ]] || die "required firmware missing or empty: $path"
done
# ADSP/CDSP/MPSS are loaded as OEM split-image segments: the .mbn header plus
# its .bXX program/table segments (the old merged single-ELF files were
# rejected by TALOS/SCM with -EINVAL).
for fw in adsp.mbn adsp.b00 adsp.b01 adsp_dtb.mbn adsp_dtb.b00 \
	cdsp.mbn cdsp.b00 cdsp_dtb.mbn cdsp_dtb.b00 \
	modem.mbn modem.b00 modem_dtb.mbn modem_dtb.b00 \
	ipa_fws.mdt ipa_fws.b00 ipa_fws.b01 ipa_fws.b02 ipa_fws.b03 ipa_fws.b04; do
	[[ -s "$SOURCE_DIR/userdata/firmware/qcom/sm8550/meizu/$fw" ]] \
		|| die "required split firmware missing or empty: $fw"
done
for fw in cs35l45-spk-dsp1-spk-prot.wmfw cs35l45-spk-dsp1-spk-prot.bin \
	cs35l45-rcv-dsp1-spk-prot.wmfw cs35l45-rcv-dsp1-spk-prot.bin \
	cs35l45-spk-dsp1-spk-cali.wmfw cs35l45-spk-dsp1-spk-cali.bin \
	cs35l45-rcv-dsp1-spk-cali.wmfw cs35l45-rcv-dsp1-spk-cali.bin \
	cs35l45-spk-dsp1-spk-diag.wmfw cs35l45-spk-dsp1-spk-diag.bin \
	cs35l45-rcv-dsp1-spk-diag.wmfw cs35l45-rcv-dsp1-spk-diag.bin; do
	[[ -s "$SOURCE_DIR/userdata/firmware/cs35l45/$fw" ]] \
		|| die "required CS35L45 firmware missing or empty: $fw"
done
[[ -s "$SOURCE_DIR/userdata/firmware/ath12k/WCN7850/hw2.0/board.bin" ]] \
	|| die "required WCN7850 board.bin missing or empty"
[[ -s "$SOURCE_DIR/userdata/firmware/qcom/sm8550/Meizu 20 (m2381)-tplg.bin" ]] \
	|| die "required AudioReach topology firmware missing or empty"

for path in "$SOURCE_DIR/userdata/audio/setup_audio.sh" \
	"$SOURCE_DIR/userdata/audio/m2381-audio-setup.service" \
	"$SOURCE_DIR/userdata/audio/bin/tinymix" \
	"$SOURCE_DIR/userdata/audio/bin/tinyplay" \
	"$SOURCE_DIR/userdata/audio/bin/tinycap"; do
	[[ -s "$path" ]] || die "required audio setup input missing or empty: $path"
done
for path in "$SOURCE_DIR/userdata/rmtfs/bin/rmtfs" \
	"$SOURCE_DIR/userdata/rmtfs/bin/qrtr-lookup" \
	"$SOURCE_DIR/userdata/rmtfs/bin/qmi_dms" \
	"$SOURCE_DIR/userdata/rmtfs/rmtfs.service" \
	"$SOURCE_DIR/userdata/rmtfs/90-rmtfs.rules"; do
	[[ -s "$path" ]] || die "required rmtfs input missing or empty: $path"
done
for path in "$SOURCE_DIR/userdata/qbt/qbt_test" \
	"$SOURCE_DIR/userdata/qbt/qbt.conf"; do
	[[ -s "$path" ]] || die "required qbt input missing or empty: $path"
done

for option in CONFIG_BLK_DEV_INITRD CONFIG_RD_XZ CONFIG_RD_ZSTD CONFIG_DEVTMPFS \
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
# USB composite gadget (CDC ACM serial + RNDIS network) via configfs, built in
# (=y) so init_boot's /init can create it before the rootfs is mounted: this
# provides the ttyGS0 console and the usb0 network interface from early boot.
# The legacy g_serial driver is disabled because only one gadget driver can own
# the UDC; configfs ACM allocates ttyGS0 and U_SERIAL_CONSOLE keeps the kernel
# console working once the function is created.
CONFIG_OPTIONS+=(--enable USB_CONFIGFS --enable USB_CONFIGFS_ACM \
	--enable USB_CONFIGFS_NCM --enable USB_CONFIGFS_RNDIS --disable USB_G_SERIAL \
	--module USB_F_ECM --module USB_F_EEM --module USB_F_FS \
	--module USB_F_MASS_STORAGE --module USB_F_SUBSET)
CONFIG_OPTIONS+=(--enable USB_DWC3_DUAL_ROLE --enable U_SERIAL_CONSOLE)
# USB PHY / Type-C stack must be built in (=y, as in the working debug kernel
# config) so dwc3 can probe and register the UDC at ~0.5s; if they stay
# modules (=m) they only load from the rootfs after systemd starts, leaving
# no USB and no ttyGS0 console whenever init cannot reach userspace.
CONFIG_OPTIONS+=(--enable DRM --enable PHY_QCOM_QMP_COMBO --enable PHY_QCOM_QMP_USB \
	--enable PHY_QCOM_EUSB2_REPEATER --enable PHY_SNPS_EUSB2 --enable TYPEC)
# All four camera sensor drivers (main s5kgn5sp, ultrawide s5kgd2sp03,
# macro s5k5e9yx04, front s5k3p9sx) built as modules.  The s5kgn5sp optional
# vdda2 regulator EPROBE_DEFER handling is fixed in the kernel tree.
CONFIG_OPTIONS+=(--module VIDEO_S5KGN5SP --module VIDEO_S5KGD2SP03 \
	--module VIDEO_S5K3P9SX --module VIDEO_S5K5E9YX04)
# Qualcomm QFP fingerprint handler (power rail + FD/IPC GPIO events).
CONFIG_OPTIONS+=(--module INPUT_QBT_HANDLER)
"$KERNEL_SRC/scripts/config" --file "$KERNEL_CONFIG" "${CONFIG_OPTIONS[@]}"
make -s -C "$KERNEL_SRC" ARCH=arm64 LLVM=1 olddefconfig
grep -qx 'CONFIG_CC_IS_CLANG=y' "$KERNEL_CONFIG" \
	|| die "kernel config did not switch to clang (ARCH=arm64 LLVM=1)"
grep -qx 'CONFIG_LD_IS_LLD=y' "$KERNEL_CONFIG" \
	|| die "kernel config did not switch to ld.lld (ARCH=arm64 LLVM=1)"
grep -qx 'CONFIG_BOOT_CONFIG=y' "$KERNEL_CONFIG" \
	|| die "CONFIG_BOOT_CONFIG could not be enabled"
for option in CONFIG_PSTORE CONFIG_PSTORE_RAM CONFIG_PSTORE_CONSOLE; do
	grep -qx "$option=y" "$KERNEL_CONFIG" \
		|| die "$option could not be enabled for ramoops diagnostics"
done
for option in CONFIG_USB_GADGET CONFIG_USB_CONFIGFS CONFIG_USB_CONFIGFS_ACM \
	CONFIG_USB_CONFIGFS_NCM CONFIG_USB_CONFIGFS_RNDIS CONFIG_U_SERIAL_CONSOLE \
	CONFIG_USB_DWC3_DUAL_ROLE; do
	grep -qx "$option=y" "$KERNEL_CONFIG" \
		|| die "$option could not be built in for the USB gadget"
done
grep -qx '# CONFIG_USB_G_SERIAL is not set' "$KERNEL_CONFIG" \
	|| die "CONFIG_USB_G_SERIAL must stay disabled so configfs owns the UDC"
for option in CONFIG_VIDEO_S5KGN5SP CONFIG_VIDEO_S5KGD2SP03 \
	CONFIG_VIDEO_S5K3P9SX CONFIG_VIDEO_S5K5E9YX04 \
	CONFIG_INPUT_QBT_HANDLER; do
	grep -qx "$option=m" "$KERNEL_CONFIG" \
		|| die "$option must be built as a module"
done
if [[ "$USB_SERIAL_DEBUG" -eq 1 ]]; then
	for option in CONFIG_USB_GADGET CONFIG_USB_DWC3_DUAL_ROLE \
		CONFIG_USB_CONFIGFS CONFIG_USB_CONFIGFS_ACM \
		CONFIG_USB_CONFIGFS_RNDIS CONFIG_U_SERIAL_CONSOLE; do
		grep -qx "$option=y" "$KERNEL_CONFIG" \
			|| die "$option could not be enabled for USB serial diagnostics"
	done
fi

KERNEL_RELEASE=$(make -s -C "$KERNEL_SRC" ARCH=arm64 LLVM=1 kernelrelease)
[[ "$KERNEL_RELEASE" != *-dirty ]] \
	|| die "kernel release '$KERNEL_RELEASE' has a -dirty suffix (uncommitted kernel changes)"

if ! make -C "$KERNEL_SRC" ARCH=arm64 LLVM=1 \
	DTC_FLAGS=-@ -j"$(nproc)" Image qcom/sm8550-meizu-m2381.dtb modules \
	> "$WORK/kernel-build.log" 2>&1; then
	tail -n 100 "$WORK/kernel-build.log" >&2
	die "mainline kernel build failed"
fi
tail -n 12 "$WORK/kernel-build.log"
[[ -s "$KERNEL_IMAGE" ]] || die "kernel Image was not produced"

# Always rebuild the modules archive from the current kernel tree: the staging
# directory is empty, so no stale lib/modules/<old release> can survive, and mv
# atomically replaces the previous archive.  Deterministic tar/gzip timestamps
# keep the derived ROOT_UUID stable when the module inputs have not changed.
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

# Package the modules as a local pacman package.  pkgver mirrors the kernel
# release ('-' is illegal in a pacman version, so it becomes '.'), and the build
# date is pinned to the kernel commit: identical inputs produce identical
# package bytes, so the derived rootfs UUID stays stable.
PKGVER=${KERNEL_RELEASE//-/.}
MODULES_PACKAGE_NAME="$MODULES_PKGNAME-$PKGVER-$MODULES_PKGREL-aarch64.pkg.tar.zst"
MODULES_PACKAGE="$WORK/$MODULES_PACKAGE_NAME"
PKG_BUILDDATE=$(git -C "$KERNEL_SRC" log -1 --format=%ct)
[[ "$PKG_BUILDDATE" =~ ^[0-9]+$ ]] || die "cannot read the kernel commit date"
printf 'Packaging %s\n' "$MODULES_PACKAGE_NAME"
fakeroot -- bash -euo pipefail -c '
modules_archive=$1
pkgroot=$2
kernel_release=$3
package=$4
pkgname=$5
pkgver=$6
pkgrel=$7
builddate=$8

mkdir -p "$pkgroot/usr"
# The modules archive root is lib/modules/...; a pacman package installs it as
# /usr/lib/modules/....  The build/source symlinks point back into the kernel
# source tree and must not be shipped.
bsdtar -xpf "$modules_archive" -C "$pkgroot/usr" --numeric-owner --same-owner \
	--exclude "lib/modules/$kernel_release/build" \
	--exclude "lib/modules/$kernel_release/source"
[[ -s "$pkgroot/usr/lib/modules/$kernel_release/modules.dep" ]]
# The archive already carries 1970 mtimes, but the usr/usr/lib directories are
# created here with the current time; pin every directory mtime so .MTREE and
# the package bytes are reproducible and the derived rootfs UUID stays stable.
find "$pkgroot/usr" -depth -type d -exec touch -d @0 {} +
cd "$pkgroot"
{
	printf "# Generated by meizu-m2381-build\n"
	printf "pkgname = %s\n" "$pkgname"
	printf "pkgbase = %s\n" "$pkgname"
	printf "pkgver = %s-%s\n" "$pkgver" "$pkgrel"
	printf "pkgdesc = Mainline Linux kernel modules for the Meizu 20 (m2381 / SM8550)\n"
	printf "url = https://github.com/typarcx/meizu-m2381-build\n"
	printf "builddate = %s\n" "$builddate"
	printf "packager = meizu-m2381-build\n"
	printf "size = %s\n" "$(du -sb usr | cut -f1)"
	printf "arch = aarch64\n"
	printf "license = GPL-2.0-only\n"
} > .PKGINFO
# Pinning the metadata mtimes keeps the package byte-identical for identical
# inputs (the .MTREE records .PKGINFO, the tar records .MTREE), so the derived
# rootfs UUID does not drift between builds.
touch -d @0 .PKGINFO
bsdtar -cf .MTREE --format=mtree \
	--options="!all,use-set,type,uid,gid,mode,time,size,md5,sha256,link" \
	.PKGINFO usr
touch -d @0 .MTREE
bsdtar -cf - .PKGINFO .MTREE usr | zstd -19 -q -o "$package"
' _ "$MODULES_ARCHIVE" "$WORK/modules-pkg" "$MODULES_RELEASE" "$MODULES_PACKAGE" \
	"$MODULES_PKGNAME" "$PKGVER" "$MODULES_PKGREL" "$PKG_BUILDDATE"
[[ -s "$MODULES_PACKAGE" ]] || die "pacman package was not created"
# The staged module tree and the fakeroot package root are no longer needed
# once the final .pkg.tar.zst exists; drop them right away.
rm -rf -- "$WORK/modules-install" "$WORK/modules-pkg"

partition_size() {
	python3 - "$OEM_DIR/rawprogram0.xml" "$1" <<'PY'
import sys
import xml.etree.ElementTree as ET

root = ET.parse(sys.argv[1]).getroot()
label = sys.argv[2]
matches = [
    entry for entry in root.findall("program")
    if entry.get("label") == label
    and entry.get("physical_partition_number") == "0"
]
if len(matches) != 1:
    raise SystemExit(f"expected exactly one physical {label} partition in rawprogram0.xml")
entry = matches[0]
sectors = int(entry.attrib["num_partition_sectors"])
sector_size = int(entry.attrib["SECTOR_SIZE_IN_BYTES"])
if sectors <= 0 or sector_size != 4096:
    raise SystemExit(f"unsupported {label} partition geometry")
print(sectors * sector_size)
PY
}
USERDATA_SIZE=$(partition_size userdata) || die "cannot read userdata partition size"
# Fingerprint of every input baked into userdata.img: the Arch rootfs archive,
# the kernel modules pacman package that the image installs, and all other files
# under source/userdata that the build installs into the rootfs (firmware blobs,
# getty/USB-gadget/network configs).  The rootfs ext4 UUID is derived from this
# digest, so any change yields a new UUID and triggers a rebuild; unchanged
# inputs keep the same UUID and reuse the cached image.  Bump
# ROOTFS_RECIPE_VERSION whenever the rootfs assembly or mke2fs options in this
# script change.
ROOTFS_RECIPE_VERSION="v31"
ROOT_UUID=$(python3 - "$ARCH_ROOTFS" "$MODULES_PACKAGE" "$SOURCE_DIR/userdata" \
	"$ROOTFS_RECIPE_VERSION" <<'PY'
import hashlib
import os
import sys
import uuid

rootfs_archive, modules_package, fix_dir, recipe = sys.argv[1:5]
digest = hashlib.sha256()
digest.update(b"meizu-m2381-rootfs\0")
digest.update(recipe.encode() + b"\0")
for path in (rootfs_archive, modules_package):
    with open(path, "rb") as archive:
        while chunk := archive.read(8 * 1024 * 1024):
            digest.update(chunk)
    digest.update(b"\0")
skip = {"arch-rootfs.tar.gz", "arch-rootfs.tar.gz.sig", "kernel-modules.tar.gz"}
fix_files = []
for dirpath, dirnames, filenames in os.walk(fix_dir):
    dirnames.sort()
    for name in filenames:
        rel = os.path.relpath(os.path.join(dirpath, name), fix_dir)
        if rel in skip:
            continue
        fix_files.append(("userdata/" + rel, os.path.join(dirpath, name)))
for rel, path in sorted(fix_files):
    st = os.stat(path)
    digest.update(b"file\0" + rel.encode() + b"\0" + oct(st.st_mode & 0o777).encode() + b"\0")
    with open(path, "rb") as f:
        while chunk := f.read(1024 * 1024):
            digest.update(chunk)
    digest.update(b"\0")
print(uuid.uuid5(uuid.NAMESPACE_URL, digest.hexdigest()))
PY
)
ROOTFS_BUILD_IMAGE="$WORK/userdata.img"
CURRENT_ROOT_UUID=
if [[ -s "$ROOTFS_IMAGE" ]]; then
	if CURRENT_ROOT_UUID=$(sparse_ext4_uuid "$ROOTFS_IMAGE" "$USERDATA_SIZE"); then
		:
	else
		printf 'Existing userdata rootfs image failed validation; rebuilding it.\n' >&2
		CURRENT_ROOT_UUID=
	fi
fi

if [[ "$CURRENT_ROOT_UUID" == "$ROOT_UUID" ]]; then
	printf 'Using userdata rootfs image that matches the current rootfs.\n'
	cp -- "$ROOTFS_IMAGE" "$ROOTFS_BUILD_IMAGE"
else
	if [[ -s "$ROOTFS_IMAGE" && -n "$CURRENT_ROOT_UUID" ]]; then
		printf 'Rootfs inputs changed; rebuilding userdata.img (UUID %s -> %s).\n' \
			"$CURRENT_ROOT_UUID" "$ROOT_UUID"
	fi
	printf '[2/5] Creating userdata rootfs from the Arch rootfs and its pacman packages\n'
	mkdir "$WORK/rootfs"
	# pacman runs against the image root: force the target architecture and
	# disable signature checks (the package is built locally by this script).
	cat > "$WORK/pacman-install.conf" <<'EOF'
[options]
Architecture = aarch64
SigLevel = Never
EOF
	fakeroot -- bash -euo pipefail -c '
	rootfs_archive=$1
	rootfs_tree=$2
	raw_image=$3
	root_uuid=$4
	root_size=$5
	fix_dir=$6
	modules_package=$7
	pacman_conf=$8

	bsdtar -xpf "$rootfs_archive" -C "$rootfs_tree" --numeric-owner --same-owner

	# Kernel modules are shipped as a pacman package, the Arch-native owner of
	# /usr/lib/modules.  Remove the stock kernel package, drop whatever module
	# tree it left behind, then install ours: the image ends up
	# pacman-consistent (pacman -Q linux-m2381) and a kernel update on the
	# device is a package upgrade instead of a userdata rewrite.  Scriptlets
	# and alpm hooks are aarch64 programs that cannot run on this host, and
	# their depmod work is already baked into the package, so both are skipped.
	hooks_dir="$rootfs_tree/usr/share/libalpm/hooks"
	if [[ -d "$hooks_dir" ]]; then
		mv -- "$hooks_dir" "$rootfs_tree/usr/share/libalpm/hooks.disabled"
	fi
	pacman_run() {
		pacman --root "$rootfs_tree" --config "$pacman_conf" --noconfirm \
			--noscriptlet --noprogressbar "$@"
	}
	if compgen -G "$rootfs_tree/var/lib/pacman/local/linux-aarch64-*" >/dev/null; then
		pacman_run -Rdd linux-aarch64
	fi
	# Drop stock linux-firmware packages for hardware this phone does not have
	# (~800 MiB of Intel/NVIDIA/AMD/MediaTek/Realtek/Broadcom/... firmware).
	# Keep linux-firmware-atheros: it carries the WCN7850 Wi-Fi (ath12k) and
	# Bluetooth (qca/hpbtfw21.tlv, hpnv21.bin) firmware this phone needs.  The
	# base linux-firmware meta package is removed too so the package database
	# has no dangling dependencies on the dropped subpackages.
	for fw_dir in "$rootfs_tree"/var/lib/pacman/local/linux-firmware-*; do
		[[ -d "$fw_dir" ]] || continue
		fw_name=$(basename -- "$fw_dir")
		fw_name=${fw_name%-*-*}
		case "$fw_name" in
			linux-firmware-atheros|linux-firmware-whence)
				continue
				;;
		esac
		pacman_run -Rdd "$fw_name"
	done
	# Stock boot artifacts are unused: our kernel comes from boot.img and the
	# DTB from vendor_boot.
	rm -rf -- "$rootfs_tree/boot"/*
	rm -rf -- "$rootfs_tree/usr/lib/modules"
	pacman_run -U "$modules_package"

	# Offline-install aarch64 packages for Wi-Fi (iw, wpa_supplicant,
	# wireless-regdb) and Bluetooth (bluez) so those radios can be configured
	# and validated on the device without needing network access first.
	if compgen -G "$fix_dir/pkgs/"*.pkg.tar.xz >/dev/null; then
		pacman_run -U "$fix_dir/pkgs/"*.pkg.tar.xz
	fi
	install -D -m 0644 -- "$modules_package" \
		"$rootfs_tree/var/cache/pacman/pkg/$(basename -- "$modules_package")"
	if [[ -d "$rootfs_tree/usr/share/libalpm/hooks.disabled" ]]; then
		mv -- "$rootfs_tree/usr/share/libalpm/hooks.disabled" "$hooks_dir"
	fi

	# Apply local customizations in /etc so systemd upgrades cannot discard them.
	mkdir -p "$rootfs_tree/etc/sysctl.d" "$rootfs_tree/etc/modprobe.d" \
		"$rootfs_tree/etc/systemd/system/getty@.service.d"
	# Keep console quiet by default; boot-time messages still reach the
	# serial/VT console through cmdline loglevel/ignore_loglevel.
	printf "kernel.printk = 1 4 1 7\n" \
		> "$rootfs_tree/etc/sysctl.d/local.conf"
	# Readable 16x32 console font for the 1080x2400 panel instead of the
	# 1px-stroke 8x16 kernel default.
	printf "KEYMAP=us\nFONT=latarcyrheb-sun32\n" \
		> "$rootfs_tree/etc/vconsole.conf"
	printf "options msm msm_dsc_stock_content=1\n" \
		> "$rootfs_tree/etc/modprobe.d/local.conf"
	cp -- "$fix_dir/getty.conf" \
		"$rootfs_tree/etc/systemd/system/getty@.service.d/override.conf"
	# systemd-vconsole-setup can hit a transient EIO right as fbcon takes
	# over the VT (KDSKBMODE on /dev/tty1 fails while the console switches
	# from dummycon to fbcon), which leaves the font unset.  Retry until it
	# succeeds so the login screen always uses latarcyrheb-sun32.
	mkdir -p "$rootfs_tree/etc/systemd/system/systemd-vconsole-setup.service.d"
	# NOTE: this block is inside the single-quoted fakeroot bash -c string, so
	# no single quote may appear here.  systemd ExecStart cannot nest quotes,
	# hence a small wrapper script.
	mkdir -p "$rootfs_tree/usr/local/sbin"
	cat > "$rootfs_tree/usr/local/sbin/vconsole-setup-retry" <<EOF
#!/bin/sh
# Retry systemd-vconsole-setup until the VT is ready; it can hit a transient
# EIO while fbcon takes over the VT, leaving the console font unset.
for i in \$(seq 1 40); do
	/usr/lib/systemd/systemd-vconsole-setup && exit 0
	sleep 0.25
done
exit 1
EOF
	chmod 0755 "$rootfs_tree/usr/local/sbin/vconsole-setup-retry"
	cat > "$rootfs_tree/etc/systemd/system/systemd-vconsole-setup.service.d/retry.conf" <<EOF
[Service]
ExecStart=
ExecStart=/usr/local/sbin/vconsole-setup-retry
EOF
	# Q6/APR/GPR audio modules and the CS35L45 amplifier codec must be
	# loaded in dependency order; the GPR services only appear once the ADSP
	# protection domain comes up, so autoload via modalias is not reliable.
	install -d "$rootfs_tree/etc/modules-load.d"
	cat > "$rootfs_tree/etc/modules-load.d/m2381-audio.conf" <<EOF
apr
snd_q6apm
q6prm
q6prm_clocks
snd_soc_cs35l45_i2c
EOF
	# USB gadget (ACM serial + NCM network) is created early by init_boot
	# /init from configfs; userspace only carries the networkd config for
	# usb0, the serial getty on ttyGS0 (no autologin), and the stock Arch sshd/networkd
	# enablement (the only custom .sh installed into the rootfs is the m2381 audio setup).
	install -D -m 0644 -- "$fix_dir/usb0.network" \
		"$rootfs_tree/etc/systemd/network/usb0.network"
	mkdir -p "$rootfs_tree/etc/systemd/system/getty.target.wants"
	ln -sfn /usr/lib/systemd/system/serial-getty@.service \
		"$rootfs_tree/etc/systemd/system/getty.target.wants/serial-getty@ttyGS0.service"
	# sshd and systemd-networkd are already enabled in the Arch rootfs
	# (multi-user.target.wants); make sure that stays true.
	mkdir -p "$rootfs_tree/etc/systemd/system/multi-user.target.wants"
	for unit in sshd.service systemd-networkd.service; do
		ln -sfn "/usr/lib/systemd/system/$unit" \
			"$rootfs_tree/etc/systemd/system/multi-user.target.wants/$unit"
	done
	# Install Qualcomm firmware squashed from the OEM modem partition.
	install -d "$rootfs_tree/usr/lib/firmware/qcom/sm8550/meizu"
	cp -- "$fix_dir/firmware/qcom/sm8550/meizu/"* \
		"$rootfs_tree/usr/lib/firmware/qcom/sm8550/meizu/"
	# GPU (Adreno 740) and video (Venus VPU) firmware extracted from the OEM
	# vendor partition; paths match what the mainline msm/venus drivers request.
	install -d "$rootfs_tree/usr/lib/firmware/qcom/sm8550" \
		"$rootfs_tree/usr/lib/firmware/qcom/vpu"
	install -m 0644 -- "$fix_dir/firmware/qcom/a740_sqe.fw" \
		"$fix_dir/firmware/qcom/gmu_gen70200.bin" \
		"$rootfs_tree/usr/lib/firmware/qcom/"
	install -m 0644 -- "$fix_dir/firmware/qcom/sm8550/a740_zap.mbn" \
		"$rootfs_tree/usr/lib/firmware/qcom/sm8550/"
	install -m 0644 -- "$fix_dir/firmware/qcom/vpu/vpu30_4v.mbn" \
		"$rootfs_tree/usr/lib/firmware/qcom/vpu/"
	# Cirrus CS35L45 DSP protection/calibration firmware (OEM vendor /firmware).
	install -d "$rootfs_tree/usr/lib/firmware"
	install -m 0644 -- "$fix_dir/firmware/cs35l45/"* \
		"$rootfs_tree/usr/lib/firmware/"
	# OEM WCN7850 (m2381) board data used by ath12k board.bin fallback.
	install -d "$rootfs_tree/usr/lib/firmware/ath12k/WCN7850/hw2.0"
	install -m 0644 -- "$fix_dir/firmware/ath12k/WCN7850/hw2.0/board.bin" \
		"$rootfs_tree/usr/lib/firmware/ath12k/WCN7850/hw2.0/board.bin"
	# AudioReach topology matching the sound card model name.
	install -d "$rootfs_tree/usr/lib/firmware/qcom/sm8550"
	install -m 0644 -- "$fix_dir/firmware/qcom/sm8550/Meizu 20 (m2381)-tplg.bin" \
		"$rootfs_tree/usr/lib/firmware/qcom/sm8550/"

	# Default AudioReach mixer setup (stereo VA DMIC0+DMIC2 with gain
	# headroom) and static tinyalsa tools, so a freshly flashed image boots
	# straight into working playback and stereo capture without manual setup.
	install -D -m 0755 -- "$fix_dir/audio/setup_audio.sh" \
		"$rootfs_tree/usr/local/bin/setup_audio.sh"
	install -m 0755 -- "$fix_dir/audio/bin/"* "$rootfs_tree/usr/local/bin/"
	install -D -m 0644 -- "$fix_dir/audio/m2381-audio-setup.service" \
		"$rootfs_tree/etc/systemd/system/m2381-audio-setup.service"
	mkdir -p "$rootfs_tree/etc/systemd/system/multi-user.target.wants"
	ln -sfn /etc/systemd/system/m2381-audio-setup.service \
		"$rootfs_tree/etc/systemd/system/multi-user.target.wants/m2381-audio-setup.service"
	install -D -m 0644 -- "$fix_dir/audio/tone3.wav" \
		"$rootfs_tree/usr/local/share/meizu-audio/tone3.wav"

	# Qualcomm remotefs (EFS) daemon: serves the modem EFS/GPT partitions
	# over QRTR via the rmtfs_mem carveout and starts the MPSS remoteproc
	# once storage is ready.  Triggered by udev when /dev/qcom_rmtfs_mem*
	# appears so it runs before the modem boots; without it the modem hits
	# the DOG watchdog ~41s after "remote processor modem is now up".
	install -m 0755 -- "$fix_dir/rmtfs/bin/"* "$rootfs_tree/usr/local/bin/"
	install -D -m 0644 -- "$fix_dir/rmtfs/rmtfs.service" \
		"$rootfs_tree/etc/systemd/system/rmtfs.service"
	install -D -m 0644 -- "$fix_dir/rmtfs/90-rmtfs.rules" \
		"$rootfs_tree/etc/udev/rules.d/90-rmtfs.rules"
	mkdir -p "$rootfs_tree/etc/systemd/system/multi-user.target.wants"
	ln -sfn /etc/systemd/system/rmtfs.service \
		"$rootfs_tree/etc/systemd/system/multi-user.target.wants/rmtfs.service"

	# Qualcomm QFP fingerprint handler: load qbt_handler at boot and ship
	# the ioctl/event test tool under /usr/local/bin.
	install -m 0755 -- "$fix_dir/qbt/qbt_test" "$rootfs_tree/usr/local/bin/qbt_test"
	install -D -m 0644 -- "$fix_dir/qbt/qbt.conf" \
		"$rootfs_tree/etc/modules-load.d/qbt.conf"

	# The entire Linux rootfs (including /home, /var and /root) lives on
	# userdata; /root stays an ordinary directory carrying its SSH keys.
	install -d -m 0755 "$rootfs_tree/home"
	install -d -m 0700 "$rootfs_tree/root"
	install -d -m 0700 "$rootfs_tree/root/.ssh"
	install -m 0600 -- "$fix_dir/root/.ssh/authorized_keys" \
		"$rootfs_tree/root/.ssh/authorized_keys"
	cat > "$rootfs_tree/etc/fstab" <<EOF
# The whole rootfs (including /root) is mounted from userdata by the kernel
# root=PARTUUID= command line; there are no extra mounts at boot.
EOF

	truncate -s "$root_size" "$raw_image"
	mke2fs -F -t ext4 -b 4096 -m 0 -L arch -N 1048576 -U "$root_uuid" \
		-E lazy_itable_init=0,lazy_journal_init=0 \
		-d "$rootfs_tree" "$raw_image"
	' _ "$ARCH_ROOTFS" "$WORK/rootfs" \
		"$WORK/userdata.raw.img" "$ROOT_UUID" "$USERDATA_SIZE" "$SOURCE_DIR/userdata" \
		"$MODULES_PACKAGE" "$WORK/pacman-install.conf"
	e2fsck -fn "$WORK/userdata.raw.img"
	# img2simg turns all-zero blocks into FILL/DON'T-CARE chunks, which
	# the device bootloader does not write to flash; stale flash content
	# then corrupts ext4 metadata (bitmaps/inode tables/journal).  Emit
	# RAW chunks for all allocated and metadata blocks instead.
	make_sparse_ext4 "$WORK/userdata.raw.img" "$ROOTFS_BUILD_IMAGE" \
		"$USERDATA_SIZE" || die "failed to build userdata sparse image"
	CURRENT_ROOT_UUID=$(sparse_ext4_uuid "$ROOTFS_BUILD_IMAGE" "$USERDATA_SIZE") \
		|| die "generated userdata rootfs sparse image failed validation"
	[[ "$CURRENT_ROOT_UUID" == "$ROOT_UUID" ]] \
		|| die "generated userdata rootfs UUID does not match derived ROOT_UUID"
	# Read the module tree and the pacman bookkeeping back out of the image.
	debugfs -R "stat /usr/lib/modules/$MODULES_RELEASE/modules.dep" \
		"$WORK/userdata.raw.img" 2>/dev/null | grep -q '^Inode:' \
		|| die "userdata rootfs image lacks /usr/lib/modules/$MODULES_RELEASE/modules.dep"
	debugfs -R "stat /var/lib/pacman/local/$MODULES_PKGNAME-$PKGVER-$MODULES_PKGREL" \
		"$WORK/userdata.raw.img" 2>/dev/null | grep -q '^Inode:' \
		|| die "userdata rootfs image does not list $MODULES_PKGNAME in the pacman database"
	if debugfs -R "cat /etc/fstab" "$WORK/userdata.raw.img" 2>/dev/null \
		| grep -qE "^[^#]*[[:space:]]/(root|home)([[:space:]]|$)"; then
		die "userdata rootfs fstab still mounts /root or /home separately"
	fi
	debugfs -R "cat /root/.ssh/authorized_keys" "$WORK/userdata.raw.img" 2>/dev/null \
		| cmp -s - "$SOURCE_DIR/userdata/root/.ssh/authorized_keys" \
		|| die "userdata rootfs /root/.ssh/authorized_keys differ from source"
	for absent_path in /usr/local/sbin/usb-gadget.sh /usr/local/sbin/ncm-netfix.sh \
		/etc/systemd/system/usb-gadget.service /etc/systemd/system/ncm-netfix.service \
		/etc/systemd/system/multi-user.target.wants/usb-gadget.service \
		/etc/systemd/system/multi-user.target.wants/ncm-netfix.service; do
		if debugfs -R "stat $absent_path" "$WORK/userdata.raw.img" 2>/dev/null \
			| grep -q '^Inode:'; then
			die "userdata rootfs image unexpectedly contains $absent_path"
		fi
	done
	for enabled_unit in sshd.service systemd-networkd.service; do
		debugfs -R "stat /etc/systemd/system/multi-user.target.wants/$enabled_unit" \
			"$WORK/userdata.raw.img" 2>/dev/null | grep -q '^Inode:' \
			|| die "userdata rootfs image does not enable $enabled_unit"
	done
	debugfs -R "cat /etc/systemd/network/usb0.network" "$WORK/userdata.raw.img" 2>/dev/null \
		| cmp -s - "$SOURCE_DIR/userdata/usb0.network" \
		|| die "userdata rootfs usb0.network differs from source"
	debugfs -R "stat /usr/lib/firmware/qcom/sm8550/meizu" "$WORK/userdata.raw.img" 2>/dev/null \
		| grep -q '^Inode:' \
		|| die "userdata rootfs image lacks Qualcomm meizu firmware"
	for fw in adsp.mbn adsp.b00 adsp.b01 adsp_dtb.mbn cdsp.mbn cdsp.b00 \
		modem.mbn modem.b00 ipa_fws.mdt ipa_fws.b00 ipa_fws.b01 ipa_fws.b02 \
		ipa_fws.b03 ipa_fws.b04; do
		debugfs -R "stat /usr/lib/firmware/qcom/sm8550/meizu/$fw" "$WORK/userdata.raw.img" 2>/dev/null \
			| grep -q '^Inode:' \
			|| die "userdata rootfs image lacks Qualcomm split firmware $fw"
	done
	debugfs -R "cat /etc/modules-load.d/m2381-audio.conf" "$WORK/userdata.raw.img" 2>/dev/null \
		| grep -qx 'snd_q6apm' \
		|| die "userdata rootfs image lacks audio modules-load.d config"
	for path in /usr/local/bin/rmtfs /usr/local/bin/qrtr-lookup \
		/usr/local/bin/qmi_dms /etc/systemd/system/rmtfs.service \
		/etc/udev/rules.d/90-rmtfs.rules \
		/etc/systemd/system/multi-user.target.wants/rmtfs.service; do
		debugfs -R "stat $path" "$WORK/userdata.raw.img" 2>/dev/null \
			| grep -q '^Inode:' \
			|| die "userdata rootfs image lacks rmtfs file $path"
	done
	for path in /usr/local/bin/qbt_test /etc/modules-load.d/qbt.conf \
		/usr/lib/modules/$MODULES_RELEASE/kernel/drivers/input/misc/qbt_handler.ko; do
		debugfs -R "stat $path" "$WORK/userdata.raw.img" 2>/dev/null \
			| grep -q '^Inode:' \
			|| die "userdata rootfs image lacks qbt file $path"
	done
	debugfs -R "cat /etc/modules-load.d/qbt.conf" "$WORK/userdata.raw.img" 2>/dev/null \
		| grep -qx 'qbt_handler' \
		|| die "userdata rootfs qbt.conf does not load qbt_handler"

	debugfs -R "stat /usr/lib/firmware/ath12k/WCN7850/hw2.0/amss.bin" "$WORK/userdata.raw.img" 2>/dev/null \
		| grep -q '^Inode:' \
		|| die "userdata rootfs image lacks WCN7850 ath12k Wi-Fi firmware"
	for fw in board.bin; do
		debugfs -R "stat /usr/lib/firmware/ath12k/WCN7850/hw2.0/$fw" "$WORK/userdata.raw.img" 2>/dev/null \
			| grep -q '^Inode:' \
			|| die "userdata rootfs image lacks WCN7850 board.bin"
	done
	for fw in cs35l45-spk-dsp1-spk-prot.wmfw cs35l45-spk-dsp1-spk-prot.bin \
		cs35l45-rcv-dsp1-spk-prot.wmfw cs35l45-rcv-dsp1-spk-prot.bin; do
		debugfs -R "stat /usr/lib/firmware/$fw" "$WORK/userdata.raw.img" 2>/dev/null \
			| grep -q '^Inode:' \
			|| die "userdata rootfs image lacks CS35L45 firmware $fw"
	done
	debugfs -R "ls -l /usr/lib/firmware/qcom/sm8550" "$WORK/userdata.raw.img" 2>/dev/null \
		| grep -Fq "Meizu 20 (m2381)-tplg.bin" \
		|| die "userdata rootfs image lacks AudioReach topology firmware"
	debugfs -R "stat /usr/lib/firmware/qca/hpbtfw21.tlv" "$WORK/userdata.raw.img" 2>/dev/null \
		| grep -q '^Inode:' \
		|| die "userdata rootfs image lacks WCN7850 Bluetooth firmware"
	for fw_path in /usr/lib/firmware/qcom/a740_sqe.fw \
		/usr/lib/firmware/qcom/gmu_gen70200.bin \
		/usr/lib/firmware/qcom/sm8550/a740_zap.mbn \
		/usr/lib/firmware/qcom/vpu/vpu30_4v.mbn; do
		debugfs -R "stat $fw_path" "$WORK/userdata.raw.img" 2>/dev/null \
			| grep -q '^Inode:' \
			|| die "userdata rootfs image lacks GPU/VPU firmware $fw_path"
	done
	# The final userdata.img is complete and verified; drop its intermediates
	# (the 225 GiB sparse raw ext4 image and the extracted rootfs tree) now.
	rm -f -- "$WORK/userdata.raw.img"
	rm -rf -- "$WORK/rootfs"
fi

# The DT /chosen/bootargs is what the kernel actually parses on this device.
# Its source carries the root=PARTUUID=@ROOT_PARTUUID@ placeholder; resolve it
# to the fixed GPT partition GUID of userdata (independent of rootfs contents),
# then assert the result.
dtc -q -I dtb -O dts -o "$WORK/kernel.dts" "$KERNEL_DTB"
grep -Fq "root=PARTUUID=$ROOT_PARTUUID_TOKEN" "$WORK/kernel.dts" \
	|| die "kernel DTB bootargs lack root=PARTUUID=$ROOT_PARTUUID_TOKEN placeholder"
sed -i "s|root=PARTUUID=$ROOT_PARTUUID_TOKEN|root=PARTUUID=$ROOT_PARTUUID|g" "$WORK/kernel.dts"
grep -Fq "root=PARTUUID=$ROOT_PARTUUID" "$WORK/kernel.dts" \
	|| die "kernel DTB bootargs do not carry root=PARTUUID=$ROOT_PARTUUID"
! grep -Fq "$ROOT_PARTUUID_TOKEN" "$WORK/kernel.dts" \
	|| die "kernel DTB still carries $ROOT_PARTUUID_TOKEN placeholder"
! grep -Fq 'root=UUID=' "$WORK/kernel.dts" \
	|| die "kernel DTB bootargs still carry root=UUID="

# The self-made DTBO targets /soc@0/spmi@c400000 by literal phandle (ABL
# resolves fragment targets by phandle and rejects target-path), and injects
# arch_timer = "/timer" into /__symbols__ at boot (also by literal phandle),
# so neither spmi_bus nor arch_timer needs to be exported.  arch_timer's
# board label is already gone from the DTS; spmi_bus is defined in
# sm8550.dtsi, so strip its export line after decompiling, give the
# /__symbols__ node itself a free phandle so the DTBO can inject the symbol
# at boot, and recompile the DTS.

# No vendor ramdisk fragment: the OEM vendor_ramdisk00 only carried Android
# first-stage files (fstab.qcom and 339 vendor .ko built for the OEM 5.15
# kernel), none of which the mainline kernel can load or our init reads;
# shipping them also wastes ~33 MiB of initramfs RAM.  ABL still hands the
# kernel one initrd made of the init_boot ramdisk (plus the bootconfig
# trailer), so vendor_boot only carries the DTB, cmdline and bootconfig.

sed -i -e '/^[[:space:]]*spmi_bus[[:space:]]*=/d' \
	-e '/^[[:space:]]*arch_timer[[:space:]]*=/d' "$WORK/kernel.dts"
! sed -n '/__symbols__ {/,/^\t};/p' "$WORK/kernel.dts" \
	| grep -qE "^[[:space:]]*(spmi_bus|arch_timer)[[:space:]]*=" \
	|| die "kernel DTB /__symbols__ still exports spmi_bus or arch_timer"
! grep -q '/abl-symbols' "$WORK/kernel.dts" \
	|| die "kernel DTB unexpectedly contains /abl-symbols placeholder nodes"
# dtc cannot label /__symbols__ from DTS source; give the node an unused
# phandle (max existing + 1) so the DTBO fragment@1 can target it.
python3 - "$WORK/kernel.dts" <<'PY'
import re
import sys
from pathlib import Path

p = Path(sys.argv[1])
s = p.read_text()
phs = [int(x, 16) for x in re.findall(r"phandle = <(0x[0-9a-fA-F]+)>", s)]
if not phs:
    raise SystemExit("kernel.dts carries no phandle values")
m = re.search(r"^(\s*)__symbols__ \{\n", s, re.M)
if not m:
    raise SystemExit("kernel.dts lacks /__symbols__ node")
ph = max(phs) + 1
if ph > 0xFFFFFFFE:
    raise SystemExit("no free phandle left for /__symbols__")
s = s[:m.end()] + m.group(1) + "\tphandle = <0x%x>;\n" % ph + s[m.end():]
p.write_text(s)
print("  /__symbols__ injected phandle=0x%x (previous max 0x%x)" % (ph, max(phs)))
PY
dtc -q -f -I dts -O dtb -o "$VENDOR_BOOT_DIR/dtb" "$WORK/kernel.dts"

# init_boot carries the generic initramfs (standard boot v4 split): the init
# there reads root=PARTUUID=... from the kernel cmdline (DTB bootargs +
# bootconfig), scans the GPT for that partition GUID and chroots into it.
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
# Compress with zstd (magic 28b52ffd).  ABL carries no compression magic; the
# kernel decompresses it (CONFIG_RD_ZSTD=y in the mainline .config).  Keep the
# magic check so a silently changed compression format is caught at build time.
( cd "$WORK/initramfs" && printf 'init\0' | cpio --null -o -H newc \
	--owner=0:0 --quiet > "$WORK/initramfs.cpio" )
zstd -19 -q -c "$WORK/initramfs.cpio" > "$WORK/initramfs.cpio.zst"
[[ -s "$WORK/initramfs.cpio.zst" ]] \
	|| die "failed to build init_boot initramfs"
[[ $(head -c 4 "$WORK/initramfs.cpio.zst" | od -An -tx1 | tr -d ' \n') == 28b52ffd ]] \
	|| die "init_boot ramdisk is not zstd (28b52ffd)"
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
#   dtb        kernel DTB with 619 natural symbols (/__symbols__ node carries
#              a phandle; spmi_bus and arch_timer not exported; root=PARTUUID)
#   bootconfig final bootconfig with kernel.root=PARTUUID=<userdata PARTUUID>
#   cmdline    vendor cmdline with root=PARTUUID=<userdata PARTUUID>
#   ramdisk    none: the OEM vendor ramdisk was Android 5.15-only payload
sed -e "s|PARTUUID=$ROOT_PARTUUID_TOKEN|PARTUUID=$ROOT_PARTUUID|g" \
	"$VENDOR_BOOT_DIR/bootconfig" > "$WORK/vendor-bootconfig"
CMDLINE=$(tr -d '\r\n' < "$VENDOR_BOOT_DIR/cmdline" \
	| sed "s|root=PARTUUID=$ROOT_PARTUUID_TOKEN|root=PARTUUID=$ROOT_PARTUUID|g")
[[ -n "$CMDLINE" ]] || die "vendor_boot/cmdline is empty"
[[ $(head -c 4 "$VENDOR_BOOT_DIR/dtb" | od -An -tx1 | tr -d ' \n') == d00dfeed ]] \
	|| die "vendor_boot/dtb is not a flattened device tree"
grep -Fq "root=PARTUUID=$ROOT_PARTUUID" <<<"$CMDLINE" \
	|| die "vendor_boot/cmdline does not carry root=PARTUUID=$ROOT_PARTUUID"
! grep -Fq "$ROOT_PARTUUID_TOKEN" <<<"$CMDLINE" \
	|| die "vendor_boot/cmdline still carries $ROOT_PARTUUID_TOKEN placeholder"
! grep -Fq "root=UUID=" <<<"$CMDLINE" \
	|| die "vendor_boot/cmdline still carries root=UUID="
grep -Fq "root = \"PARTUUID=$ROOT_PARTUUID\"" "$WORK/vendor-bootconfig" \
	|| die "vendor_boot/bootconfig does not provide rootfs PARTUUID"
! grep -Fq "$ROOT_PARTUUID_TOKEN" "$WORK/vendor-bootconfig" \
	|| die "vendor_boot/bootconfig still carries $ROOT_PARTUUID_TOKEN placeholder"
# USB serial debug builds append the diagnostic console to the stored cmdline
if [[ "$USB_SERIAL_DEBUG" -eq 1 ]]; then
	FINAL_CMDLINE="$CMDLINE $DIST_EXTRA"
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

# Self-made DTBO: dtbo.dts is an overlay template (/plugin/ + two fragments
# whose targets are literal phandles read from the freshly built base DTB;
# ABL does not support target-path, and phandles need no symbol).  fragment@0
# is an empty no-op targeting /soc@0/spmi@c400000 with a dummy &tlmm reference
# keeping a legal, resolvable __fixups__ node.  fragment@1 targets the base
# /__symbols__ node and injects arch_timer = "/timer".  For each of the 10 OEM
# meizu,board-id cards, fill in the OEM model / meizu,chip-version / board-id,
# compile on the fly with dtc -@ and pack the table.
python3 - "$WORK" "$DTBO_SOURCE" "$OEM_DIR/dtbo_a.img" "$WORK/dtbo-table.img" "$DTBO_SIZE" "$VENDOR_BOOT_DIR/dtb" <<'PY'
import struct
import subprocess
import sys
from pathlib import Path

work, tpl_path, oem_path, output, part_size, base_dtb_path = sys.argv[1:7]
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
def fdt_path_phandle(dtb, want):
    o_st, o_str, sz = be32(dtb, 8), be32(dtb, 12), be32(dtb, 32)
    strs = dtb[o_str:o_str + sz]
    o, stack = o_st, []
    while o + 4 <= len(dtb):
        tag = be32(dtb, o)
        o += 4
        if tag == 1:
            e = dtb.find(b"\x00", o)
            stack.append(dtb[o:e].decode())
            o = al(e + 1, 4)
            if "/" + "/".join(x for x in stack if x) == want:
                while o + 4 <= len(dtb):
                    t2 = be32(dtb, o)
                    o += 4
                    if t2 == 4:
                        continue
                    if t2 == 2:
                        return None
                    if t2 != 3:
                        return None
                    ln, no = be32(dtb, o), be32(dtb, o + 4)
                    o += 8
                    e2 = strs.find(b"\x00", no)
                    nm = strs[no:e2] if e2 > no else b""
                    if nm == b"phandle" and ln == 4:
                        return be32(dtb, o)
                    o = al(o + ln, 4)
                return None
        elif tag == 2:
            stack.pop()
        elif tag == 3:
            ln, no = be32(dtb, o), be32(dtb, o + 4)
            o = al(o + 8 + ln, 4)
        elif tag == 9:
            break
    return None


base_dtb = Path(base_dtb_path).read_bytes()
spmi_phandle = fdt_path_phandle(base_dtb, "/soc@0/spmi@c400000")
if spmi_phandle is None:
    raise SystemExit("base DTB lacks /soc@0/spmi@c400000 phandle")
print("  spmi target phandle=0x%x" % spmi_phandle)
syms_phandle = fdt_path_phandle(base_dtb, "/__symbols__")
if syms_phandle is None:
    raise SystemExit("base DTB lacks /__symbols__ node phandle")
print("  /__symbols__ phandle=0x%x" % syms_phandle)

template = Path(tpl_path).read_text()
for ph in ("@MODEL@", "@CHIP@", "@BOARD0@", "@BOARD1@", "@SPMIPHANDLE@", "@SYMSHANDLE@"):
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
           .replace("@BOARD0@", str(b0)).replace("@BOARD1@", str(b1))
           .replace("@SPMIPHANDLE@", "0x%x" % spmi_phandle)
           .replace("@SYMSHANDLE@", "0x%x" % syms_phandle))
    src = entry_dir / ("entry%d.dts" % i)
    dst = entry_dir / ("entry%d.dtb" % i)
    src.write_text(dts)
    subprocess.run(["dtc", "-q", "-@", "-I", "dts", "-O", "dtb",
                    "-o", str(dst), str(src)], check=True)
    dt = dst.read_bytes()
    if len(dt) < 40 or be32(dt, 0) != 0xD00DFEED:
        raise SystemExit("DTBO entry %d is not a valid flattened device tree" % i)
    if b"__fixups__" not in dt or b"tlmm" not in dt or b"arch_timer" not in dt:
        raise SystemExit("DTBO entry %d lacks __fixups__/tlmm or arch_timer overlay" % i)
    if b"spmi_bus" in dt or b"target-path" in dt or b"/timer" not in dt:
        raise SystemExit("DTBO entry %d has wrong symbol injection/target-path" % i)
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
( cd "$WORK/check-initramfs" && zstd -d -q -c "$WORK/check-init-boot/ramdisk" | \
	cpio -idmu --quiet )
[[ -s "$WORK/check-initramfs/init" ]] \
	|| die "init_boot initramfs does not contain /init"
[[ $(cd "$WORK/check-initramfs" && find . -mindepth 1 | wc -l) -eq 1 ]] \
	|| die "init_boot initramfs must contain only /init"
grep -q 'ramdisk size: 0' "$WORK/init-boot-check.txt" \
	&& die "init_boot ramdisk unexpectedly empty"

unpack_bootimg --boot_img "$WORK/vendor_boot.img" \
	--out "$WORK/check-vendor-boot" > "$WORK/vendor-boot-check.txt"
grep -Fq 'vendor ramdisk total size: 0' "$WORK/vendor-boot-check.txt" \
	|| die "vendor_boot unexpectedly carries a vendor ramdisk"
grep -Fq 'vendor ramdisk table size: 0' "$WORK/vendor-boot-check.txt" \
	|| die "vendor_boot unexpectedly carries a vendor ramdisk table"
[[ ! -e "$WORK/check-vendor-boot/vendor_ramdisk00" ]] \
	|| die "vendor_boot unexpectedly extracted a vendor ramdisk fragment"
cmp -s "$VENDOR_BOOT_DIR/dtb" "$WORK/check-vendor-boot/dtb" \
	|| die "vendor_boot DTB readback does not match the source"
cmp -s "$WORK/vendor-bootconfig" "$WORK/check-vendor-boot/bootconfig" \
	|| die "vendor bootconfig readback does not match"
VENDOR_ARCH_FORMAT=$(unpack_bootimg --boot_img "$WORK/vendor_boot.img" \
	--out "$WORK/unpack-stage" --format=mkbootimg)
VENDOR_ARCH_PREFIX=$(sed "s| --vendor_cmdline '.*' --board.*| --vendor_cmdline '' --board|" <<<"$VENDOR_ARCH_FORMAT")
VENDOR_OEM_PREFIX=$(sed "s| --vendor_cmdline '.*' --board.*| --vendor_cmdline '' --board|" <<<"$VENDOR_BOOT_FORMAT")
[[ "$VENDOR_ARCH_PREFIX" == "$VENDOR_OEM_PREFIX" ]] \
	|| die "vendor_boot header parameters differ from the OEM image"
VENDOR_ARCH_CMDLINE=$(sed -n \
	"s/.*--vendor_cmdline '\\(.*\\)' --board.*/\\1/p" <<<"$VENDOR_ARCH_FORMAT")
[[ "$VENDOR_ARCH_CMDLINE" == "$FINAL_CMDLINE" ]] \
	|| die "vendor command line differs from OEM plus spoof parameters"
grep -Fq "kernel.root = \"PARTUUID=$ROOT_PARTUUID\"" "$WORK/vendor-bootconfig.list" \
	|| die "vendor bootconfig does not provide the rootfs PARTUUID"
grep -Fq 'kernel.rootwait = "1"' "$WORK/vendor-bootconfig.list" \
	|| die "vendor bootconfig does not provide rootwait"
dtc -q -I dtb -O dts -o "$WORK/vendor-readback.dts" "$WORK/check-vendor-boot/dtb"
grep -Fq "root=PARTUUID=$ROOT_PARTUUID" "$WORK/vendor-readback.dts" \
	|| die "vendor_boot DTB chosen bootargs does not use root=PARTUUID"
! grep -Fq "root=UUID=" "$WORK/vendor-readback.dts" \
	|| die "vendor_boot DTB chosen bootargs still uses root=UUID="
! grep -Fq "$ROOT_PARTUUID_TOKEN" "$WORK/vendor-readback.dts" \
	|| die "vendor_boot DTB chosen bootargs still carries $ROOT_PARTUUID_TOKEN"

printf '[5/5] Applying ABL contract spoofing and installing the flash package\n'
python3 - "$WORK" "$OEM_DIR/dtbo_a.img" "$WORK/dist" "$FINAL_CMDLINE" "$DTBO_SIZE" <<'PY'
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
    assert dt != orig_dtbo, 'dtbo image is still the OEM dtbo_a.img'
    f = {'orig': al(total, psz)}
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
print('  flash package verified in %s' % out_dir)
PY

rm -rf -- "$DIST_DIR"
mv -- "$WORK/dist" "$DIST_DIR"
if [[ -s "$ROOTFS_BUILD_IMAGE" ]]; then
	mv -- "$ROOTFS_BUILD_IMAGE" "$ROOTFS_IMAGE"
fi
mv -- "$MODULES_PACKAGE" "$DIST_DIR/$MODULES_PACKAGE_NAME"
(
	cd "$DIST_DIR"
	avbtool verify_image --image vbmeta.img --follow_chain_partitions
)
SPOOF_SUBDIR=$(basename -- "$DIST_DIR")
(
	cd "$WORKSPACE"
	sha256sum "$SPOOF_SUBDIR"/*.img "$SPOOF_SUBDIR"/*.pkg.tar.zst > "$WORK/$CHECKSUM_FILENAME"
)
mv -- "$WORK/$CHECKSUM_FILENAME" "$WORKSPACE/$CHECKSUM_FILENAME"

printf '[verify] Running post-build verification\n'
"$WORKSPACE/verify.sh" "$DIST_DIR" "$KERNEL_SRC" "$WORKSPACE/$CHECKSUM_FILENAME"

cat "$WORKSPACE/$CHECKSUM_FILENAME"
printf '\nBuilt and verified the flash package in %s\n' "$DIST_DIR"
