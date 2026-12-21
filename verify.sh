#!/usr/bin/env bash
# Post-build verification for the Meizu 20 flash package.
# build.sh runs this automatically at the end of every build. Standalone usage:
#   ./verify.sh [dist-dir] [kernel-src] [checksum-file]
set -euo pipefail

BASE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
DIST_DIR=${1:-$BASE_DIR/dist}
KERNEL_SRC=${2:-${KERNEL_SRC:-$(dirname -- "$BASE_DIR")/m2381-linux}}
CHECKSUM_FILE=${3:-$BASE_DIR/SHA256SUMS.txt}
OEM_DIR=${OEM_DIR:-$(dirname -- "$BASE_DIR")/原厂}
KERNEL_IMAGE="$KERNEL_SRC/arch/arm64/boot/Image"
KERNEL_DTB="$KERNEL_SRC/arch/arm64/boot/dts/qcom/sm8550-meizu-m2381.dtb"
MODULES_ARCHIVE="$BASE_DIR/source/userdata/kernel-modules.tar.gz"
ROOT_PARTUUID="2ecf7789-537d-16df-f8f0-dbba2d080798"
ROOT_PARTUUID_TOKEN="@ROOT_PARTUUID@"
MODULES_PKGNAME=$(sed -n 's/^MODULES_PKGNAME="\([^"]*\)"$/\1/p' "$BASE_DIR/build.sh")
INIT_SOURCE="$BASE_DIR/source/init_boot/init.c"

ok() { printf '  OK: %s\n' "$*"; }
die() { printf '  FAIL: %s\n' "$*" >&2; exit 1; }

for cmd in aarch64-linux-gnu-gcc avbtool bsdtar cmp cpio dtc git python3 sha256sum \
	stat tar unpack_bootimg zstd; do
	command -v "$cmd" >/dev/null || die "required command not found: $cmd"
done

[[ -s "$CHECKSUM_FILE" ]] || die "checksum file missing: $CHECKSUM_FILE"
[[ -d "$DIST_DIR" ]] || die "dist directory missing: $DIST_DIR"
[[ -s "$OEM_DIR/dtbo_a.img" ]] || die "OEM dtbo input missing: $OEM_DIR/dtbo_a.img"

TMP=$(mktemp -d "$BASE_DIR/source/.verify.XXXXXX")
trap 'rm -rf -- "$TMP"' EXIT

printf '[verify] post-build verification (%s)\n' "$DIST_DIR"

# Resolve image filenames from the checksum manifest (debug builds use -debug.img).
mapfile -t IMG_NAMES < <(awk 'NF >= 2 { n = $2; sub(/^.*\//, "", n); print n }' "$CHECKSUM_FILE")
name_for() {
	local want=$1 alt n
	alt="${want%.img}-debug.img"
	for n in "${IMG_NAMES[@]}"; do
		[[ "$n" == "$want" || "$n" == "$alt" ]] && { printf '%s' "$n"; return 0; }
	done
	return 1
}
BOOT_NAME=$(name_for boot.img) || die "boot.img not listed in checksum manifest"
INIT_BOOT_NAME=$(name_for init_boot.img) || die "init_boot.img not listed"
VENDOR_BOOT_NAME=$(name_for vendor_boot.img) || die "vendor_boot.img not listed"
DTBO_NAME=$(name_for dtbo.img) || die "dtbo.img not listed"
VBMETA_NAME=$(name_for vbmeta.img) || die "vbmeta.img not listed"
USERDATA_NAME=$(name_for userdata.img) || die "userdata.img not listed"
MODULES_PKG_NAME=
for n in "${IMG_NAMES[@]}"; do
	[[ "$n" == "$MODULES_PKGNAME-"*.pkg.tar.zst ]] && { MODULES_PKG_NAME=$n; break; }
done
[[ -n "$MODULES_PKG_NAME" ]] \
	|| die "$MODULES_PKGNAME pacman package not listed in the checksum manifest"

# 1. Read back the checksum manifest (paths are relative to BASE_DIR).
N=0
while read -r line; do
	[[ -n "$line" ]] || continue
	( cd "$BASE_DIR" && printf '%s\n' "$line" | sha256sum -c - >/dev/null ) \
		|| die "checksum mismatch: $line"
	N=$((N + 1))
done < "$CHECKSUM_FILE"
[[ "$N" -eq 7 ]] || die "expected 7 checksum entries, got $N"
ok "checksum readback ($N/7)"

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
# 1b. userdata.img is the cached rootfs sparse ext4 image (225 GiB userdata
#     partition, the whole Linux rootfs including /root).  Read its ext4 UUID
#     (kept as an image identity only) and validate geometry/format.  Boot
#     images locate root via userdata's fixed GPT PARTUUID, so
#     rootfs/module/firmware rebuilds never change boot images.
sparse_ext4_info() {
	python3 - "$1" "$2" <<'PY'
import struct
import sys
import uuid

path, expected_size = sys.argv[1], int(sys.argv[2])
with open(path, 'rb') as image:
    header = image.read(28)
    magic, _, _, fh, ch, bs, blocks, chunks, _ = struct.unpack('<IHHHHIIII', header)
    if magic != 0xED26FF3A or bs != 4096:
        raise SystemExit('  FAIL: image is not a 4 KiB sparse image')
    if blocks * bs != expected_size:
        raise SystemExit('  FAIL: sparse image size does not match partition size')
    import os
    image_size = os.path.getsize(path)
    image.seek(fh)
    first = None
    out_block = 0
    for _ in range(chunks):
        chunk = image.read(ch)
        if len(chunk) != ch:
            raise SystemExit('  FAIL: truncated sparse chunk header')
        # chunk_sz = output blocks, total_sz = bytes incl. chunk header.
        ctype, _, cblocks, ctotal = struct.unpack_from('<HHII', chunk)
        if ctotal < ch:
            raise SystemExit('  FAIL: invalid sparse chunk total size')
        payload = ctotal - ch
        if ctype == 0xCAC1:
            if payload != cblocks * bs:
                raise SystemExit('  FAIL: malformed RAW sparse chunk')
        elif ctype == 0xCAC2:
            if payload != 4:
                raise SystemExit('  FAIL: malformed FILL sparse chunk')
        elif ctype == 0xCAC3:
            if payload != 0:
                raise SystemExit('  FAIL: malformed DONT_CARE sparse chunk')
        elif ctype == 0xCAC4:
            if payload != 4:
                raise SystemExit('  FAIL: malformed CRC32 sparse chunk')
            cblocks = 0
        else:
            raise SystemExit('  FAIL: unsupported sparse chunk type')
        if cblocks and out_block + cblocks > blocks:
            raise SystemExit('  FAIL: sparse chunks exceed partition size')
        if payload > image_size - image.tell():
            raise SystemExit('  FAIL: truncated sparse chunk payload')
        if out_block == 0 and cblocks:
            if ctype == 0xCAC1:
                first = image.read(bs)
                consumed = bs
            elif ctype == 0xCAC2:
                first = image.read(4) * (bs // 4)
                consumed = 4
            else:
                first = bytes(bs)
                consumed = 0
            image.seek(payload - consumed, 1)
        else:
            image.seek(payload, 1)
        out_block += cblocks
    if out_block != blocks:
        raise SystemExit('  FAIL: sparse chunks do not cover the partition')
    if first is None or first[1024 + 0x38:1024 + 0x3A] != b'\x53\xef':
        raise SystemExit('  FAIL: image has no ext4 superblock')
    print(uuid.UUID(bytes=first[1024 + 0x68:1024 + 0x78]))
PY
}
ROOT_UUID=$(sparse_ext4_info "$DIST_DIR/$USERDATA_NAME" "$USERDATA_SIZE") \
	|| die "cannot read userdata rootfs ext4 UUID"
[[ "$ROOT_UUID" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] \
	|| die "invalid userdata rootfs ext4 UUID: '$ROOT_UUID'"
ok "userdata rootfs ext4 UUID = $ROOT_UUID (image identity; boot uses root=PARTUUID=$ROOT_PARTUUID)"
# 2. Kernel source tree is still at the pinned commit and built with the
#    clang/LLVM configuration (52-bit VA/PA, KASLR, g_serial console, zstd).
COMMIT=$(sed -n 's/^KERNEL_COMMIT=//p' "$BASE_DIR/kernel.lock" | head -n 1)
[[ -n "$COMMIT" ]] || die "kernel.lock has no KERNEL_COMMIT"
HEAD=$(git -C "$KERNEL_SRC" rev-parse HEAD 2>/dev/null) \
	|| die "cannot read git HEAD in $KERNEL_SRC"
[[ "$HEAD" == "$COMMIT" ]] || die "kernel HEAD $HEAD != kernel.lock $COMMIT"
[[ -z "$(git -C "$KERNEL_SRC" status --porcelain --untracked-files=no)" ]] \
	|| die "kernel tree has uncommitted changes (would produce a -dirty release)"
for pair in "ARM64_VA_BITS=52" "ARM64_PA_BITS=52" \
	"USB_CONFIGFS=y" "USB_CONFIGFS_ACM=y" "USB_CONFIGFS_NCM=y" \
	"USB_CONFIGFS_RNDIS=y" "U_SERIAL_CONSOLE=y" "RD_ZSTD=y"; do
	grep -qx "CONFIG_$pair" "$KERNEL_SRC/.config" \
		|| die "kernel config missing CONFIG_$pair"
done
grep -qx '# CONFIG_USB_G_SERIAL is not set' "$KERNEL_SRC/.config" \
	|| die "legacy CONFIG_USB_G_SERIAL must be disabled (configfs owns the UDC)"
grep -qx 'CONFIG_CC_IS_CLANG=y' "$KERNEL_SRC/.config" \
	|| die "kernel must be built with clang (ARCH=arm64 LLVM=1)"
grep -qx 'CONFIG_LD_IS_LLD=y' "$KERNEL_SRC/.config" \
	|| die "kernel must be linked with ld.lld (ARCH=arm64 LLVM=1)"
ok "kernel HEAD pinned ($HEAD), clang/LLD + 52-bit + configfs ACM/NCM + RD_ZSTD config"

# 3. boot.img carries the freshly built kernel Image.
unpack_bootimg --boot_img "$DIST_DIR/$BOOT_NAME" --out "$TMP/boot" \
	> "$TMP/boot.txt" 2>&1 || die "cannot unpack $BOOT_NAME"
cmp -s "$TMP/boot/kernel" "$KERNEL_IMAGE" \
	|| die "boot.img kernel differs from $KERNEL_IMAGE"
ok "boot.img kernel == kernel Image ($(stat -c %s "$KERNEL_IMAGE") B)"

# 4. vendor_boot.img carries the kernel DTB (natural /__symbols__ from -@,
#    622 symbols with neither spmi_bus nor arch_timer; the /__symbols__ node
#    carries an injected phandle for the DTBO runtime symbol injection; no
#    /abl-symbols placeholders, fixed root=PARTUUID bootargs) and no vendor
#    ramdisk fragment (the OEM one was Android 5.15-only payload).
unpack_bootimg --boot_img "$DIST_DIR/$VENDOR_BOOT_NAME" --out "$TMP/vb" \
	> "$TMP/vb.txt" 2>&1 || die "cannot unpack $VENDOR_BOOT_NAME"
grep -Fq 'vendor ramdisk total size: 0' "$TMP/vb.txt" \
	|| die "vendor_boot unexpectedly carries a vendor ramdisk"
grep -Fq 'vendor ramdisk table size: 0' "$TMP/vb.txt" \
	|| die "vendor_boot unexpectedly carries a vendor ramdisk table"
[[ ! -e "$TMP/vb/vendor_ramdisk00" ]] \
	|| die "vendor_boot unexpectedly carries a vendor ramdisk fragment"
dtc -q -I dtb -O dts -o "$TMP/vb.dts" "$TMP/vb/dtb" \
	|| die "cannot decompile vendor_boot dtb"
python3 - "$TMP/vb/dtb" <<'PY'
import struct, sys

def be32(d, o):
    return struct.unpack_from('>I', d, o)[0]

def parse(dtb):
    assert be32(dtb, 0) == 0xD00DFEED, 'not a flattened device tree'
    o_st, o_str, sz = be32(dtb, 8), be32(dtb, 12), be32(dtb, 32)
    strs = dtb[o_str:o_str + sz]
    o, path, props = o_st, [], {}
    while o + 4 <= len(dtb):
        tag = be32(dtb, o); o += 4
        if tag == 1:
            e = dtb.find(b'\x00', o)
            path.append(dtb[o:e].decode())
            o = (e + 4) & ~3
            props['/' + '/'.join(x for x in path if x)] = {}
        elif tag == 2:
            path.pop()
        elif tag == 3:
            ln, no = be32(dtb, o), be32(dtb, o + 4); o += 8
            e = strs.find(b'\x00', no)
            nm = strs[no:e].decode()
            val = bytes(dtb[o:o + ln]); o = (o + ln + 3) & ~3
            props['/' + '/'.join(x for x in path if x)][nm] = val
        elif tag == 9:
            break
    return props

base = parse(open(sys.argv[1], 'rb').read())
syms = {k: v.split(b'\x00')[0].decode() for k, v in base['/__symbols__'].items() if k != 'phandle'}
check = lambda c, m: (_ for _ in ()).throw(SystemExit('  FAIL: ' + m)) if not c else None
# The DTB is the stock kernel DTB compiled with DTC_FLAGS=-@; its natural
# /__symbols__ table is trimmed of spmi_bus and arch_timer because the
# self-made DTBO targets nodes by literal phandle and injects arch_timer
# into /__symbols__ at boot.  The /__symbols__ node itself must carry the
# injected phandle that DTBO fragment@1 targets.
# 3 labels were removed with the bogus FSA4480 mux and usb_phy pinctrl nodes.
# v39: the 3 i2c-gpio touch pinctrl labels were removed again when Goodix moved
# back to the hardware QUP i2c4 (622 -> 619); no bit-bang bus labels remain.
# +4 labels: qbt_handler (QFP handler), fp_1v8 regulator, fp_default/fp_enable
# pinctrl states (619 -> 623).
check(len(syms) == 623, 'expected 623 natural symbols, got %d' % len(syms))
check('arch_timer' not in syms, '__symbols__ still exports arch_timer (label left in DTS?)')
check('spmi_bus' not in syms, '__symbols__ still exports spmi_bus')
check('/abl-symbols' not in base, '/abl-symbols placeholder container must not exist')
check(not any(v.startswith('/abl-symbols/') for v in syms.values()),
      'placeholder symbols must not exist')
check('phandle' in base['/__symbols__'] and len(base['/__symbols__']['phandle']) == 4,
      '/__symbols__ node lacks an injected phandle')
check('/timer' in base and b'arm,armv8-timer' in base['/timer'].get('compatible', b''),
      '/timer node missing or not arm,armv8-timer')
print('  OK: kernel DTB /__symbols__=%d natural symbols, no spmi_bus/arch_timer export, /__symbols__ phandle=0x%x'
      % (len(syms), struct.unpack('>I', base['/__symbols__']['phandle'])[0]))
PY
grep -Fq "root=PARTUUID=$ROOT_PARTUUID" "$TMP/vb.dts" \
	|| die "vendor_boot DTB bootargs lack root=PARTUUID=$ROOT_PARTUUID"
! grep -Fq "$ROOT_PARTUUID_TOKEN" "$TMP/vb.dts" \
	|| die "vendor_boot DTB bootargs still carry $ROOT_PARTUUID_TOKEN placeholder"
! grep -Fq 'root=UUID=' "$TMP/vb.dts" || die "vendor_boot DTB bootargs still use root=UUID="
grep -Fq "root = \"PARTUUID=$ROOT_PARTUUID\"" "$TMP/vb/bootconfig" \
	|| die "vendor_boot bootconfig lacks root = PARTUUID=$ROOT_PARTUUID"
! grep -Fq "$ROOT_PARTUUID_TOKEN" "$TMP/vb/bootconfig" \
	|| die "vendor_boot bootconfig still carries $ROOT_PARTUUID_TOKEN placeholder"
[[ $(tr -d '\r\n' < "$TMP/vb/bootconfig" | grep -c "root = \"PARTUUID=$ROOT_PARTUUID\"") -eq 1 ]] \
	|| die "vendor_boot bootconfig root entry malformed"
ok "vendor_boot dtb is the kernel DTB (623 natural symbols, /__symbols__ phandle injected, root=PARTUUID=$ROOT_PARTUUID)"

# 5. init_boot initramfs contains only /init, rebuilt from the current init.c.
unpack_bootimg --boot_img "$DIST_DIR/$INIT_BOOT_NAME" --out "$TMP/ib" \
	> "$TMP/ib.txt" 2>&1 || die "cannot unpack $INIT_BOOT_NAME"
mkdir -p "$TMP/root"
[[ $(head -c 4 "$TMP/ib/ramdisk" | od -An -tx1 | tr -d ' \n') == 28b52ffd ]] \
	|| die "init_boot ramdisk is not zstd (28b52ffd)"
( cd "$TMP/root" && zstd -d -q -c "$TMP/ib/ramdisk" | cpio -idm --quiet ) \
	> "$TMP/cpio.txt" 2>&1 || die "cannot unpack initramfs cpio"
[[ -s "$TMP/root/init" ]] || die "init_boot initramfs does not contain /init"
[[ $(cd "$TMP/root" && find . -mindepth 1 | wc -l) -eq 1 ]] \
	|| die "init_boot initramfs must contain only /init"
aarch64-linux-gnu-gcc -O2 -static -Wall -Wno-format-truncation \
	-o "$TMP/init.rebuilt" "$INIT_SOURCE" > "$TMP/gcc.txt" 2>&1 \
	|| die "cannot rebuild init.c"
cmp -s "$TMP/init.rebuilt" "$TMP/root/init" \
	|| die "initramfs /init differs from a rebuild of init.c"
ok "init_boot /init == rebuilt from init.c"

# 6. Final DTBO is the self-made overlay: 10 OEM board cards; fragment@0 is an
#    empty no-op targeting /soc@0/spmi@c400000 by literal phandle (placeholder
#    fixup &tlmm); fragment@1 targets the base /__symbols__ node by literal
#    phandle and injects arch_timer = "/timer".  Its single fixup resolves in
#    the kernel DTB symbols.
if ! python3 - "$TMP/vb/dtb" "$TMP/ib/ramdisk" "$DIST_DIR/$DTBO_NAME" "$OEM_DIR/dtbo_a.img" <<'PY'
import struct, sys

def be32(d, o):
    return struct.unpack_from('>I', d, o)[0]

def parse(dtb):
    assert be32(dtb, 0) == 0xD00DFEED, 'not a flattened device tree'
    o_st, o_str, sz = be32(dtb, 8), be32(dtb, 12), be32(dtb, 32)
    strs = dtb[o_str:o_str + sz]
    o, path, props = o_st, [], {}
    while o + 4 <= len(dtb):
        tag = be32(dtb, o); o += 4
        if tag == 1:
            e = dtb.find(b'\x00', o)
            path.append(dtb[o:e].decode())
            o = (e + 4) & ~3
            props['/' + '/'.join(x for x in path if x)] = {}
        elif tag == 2:
            path.pop()
        elif tag == 3:
            ln, no = be32(dtb, o), be32(dtb, o + 4); o += 8
            e = strs.find(b'\x00', no)
            nm = strs[no:e].decode()
            val = bytes(dtb[o:o + ln]); o = (o + ln + 3) & ~3
            props['/' + '/'.join(x for x in path if x)][nm] = val
        elif tag == 9:
            break
    return props

base = parse(open(sys.argv[1], 'rb').read())
syms = {k: v.split(b'\x00')[0].decode() for k, v in base['/__symbols__'].items() if k != 'phandle'}
dtbo = open(sys.argv[3], 'rb').read()
oem_dtbo = open(sys.argv[4], 'rb').read()
assert dtbo != oem_dtbo, 'dtbo.img is still the OEM dtbo_a.img'
m, total, hs, es, ec, eo = [be32(dtbo, i * 4) for i in range(6)]
assert m == 0xD7B7AB1E, 'dtbo magic mismatch'
assert ec == 10, 'dtbo entry_count is %d, expected 10' % ec
om, ot, ohs, oes, oec, oeo = [be32(oem_dtbo, i * 4) for i in range(6)]
assert oec == ec, 'OEM dtbo entry count differs'

def _board(dt, hdr_off, entry_size, i):
    f = [be32(dt, hdr_off + i * entry_size + j * 4) for j in range(8)]
    ov = parse(dt[f[1]:f[1] + f[0]])
    return ov, f

required = set()
syms_phandle = struct.unpack('>I', base['/__symbols__']['phandle'])[0]
for i in range(ec):
    ov, f = _board(dtbo, eo, es, i)
    assert '/__fixups__' in ov, 'entry %d lacks __fixups__' % i
    assert set(ov['/__fixups__']) == {'tlmm'}, \
        'entry %d fixup set is not the self-made tlmm-only contract' % i
    frag = ov.get('/fragment@0')
    assert frag is not None and 'target-path' not in frag, \
        'entry %d must target by phandle, not target-path' % i
    assert struct.unpack('>I', frag['target'])[0] == \
        struct.unpack('>I', base['/soc@0/spmi@c400000']['phandle'])[0], \
        'entry %d target phandle != base /soc@0/spmi@c400000 phandle' % i
    inj = ov.get('/fragment@1')
    assert inj is not None and 'target-path' not in inj, \
        'entry %d lacks fragment@1 phandle injection (or uses target-path)' % i
    assert struct.unpack('>I', inj['target'])[0] == syms_phandle, \
        'entry %d fragment@1 target != base /__symbols__ phandle' % i
    assert ov.get('/fragment@1/__overlay__', {}).get('arch_timer') == b'/timer\x00', \
        'entry %d fragment@1 must inject arch_timer = "/timer"' % i
    oov, _ = _board(oem_dtbo, oeo, oes, i)
    assert ov.get('/meizu,board-id') == oov.get('/meizu,board-id'), \
        'entry %d meizu,board-id differs from OEM' % i
    assert ov.get('/model') == oov.get('/model'), \
        'entry %d model differs from OEM' % i
    assert ov.get('/meizu,chip-version') == oov.get('/meizu,chip-version'), \
        'entry %d chip-version differs from OEM' % i
    for s in ov['/__fixups__']:
        required.add(s)
        assert s in syms, 'entry %d: symbol %s missing from kernel DTB __symbols__' % (i, s)
        target = syms[s]
        assert target in base and 'phandle' in base[target], \
            'entry %d: target %s missing phandle' % (i, target)
print('  OK: self-made DTBO 10/10 entries (boards match OEM), targets by literal phandle, arch_timer injected into /__symbols__, %d fixup symbol resolved by kernel DTB' % len(required))
PY
then
	die "self-made DTBO contract verification failed"
fi
ok "dtbo.img == self-made no-op DTBO, fixups resolve against the kernel DTB symbols"

# 7. Module package matches the running kernel release and excludes cameras.
MOD_REL=$(tar -tzf "$MODULES_ARCHIVE" \
	| sed -n 's#^lib/modules/\([^/]*\)/modules\.dep$#\1#p' | head -n 1)
KREL=$(cat "$KERNEL_SRC/include/config/kernel.release")
[[ -n "$MOD_REL" && "$MOD_REL" == "$KREL" ]] \
	|| die "module package release '$MOD_REL' != kernel.release '$KREL'"
[[ "$KREL" != *-dirty ]] \
	|| die "kernel.release '$KREL' has a -dirty suffix; commit kernel changes"
MODULE_LIST=$(tar -tzf "$MODULES_ARCHIVE") \
	|| die "cannot list module package"
for m in s5kgn5sp s5kgd2sp03 s5k3p9sx s5k5e9yx04; do
	grep -q "/$m\.ko$" <<<"$MODULE_LIST" \
		|| die "camera module $m.ko is missing from the module package"
done
ok "module package release == kernel.release ($KREL), camera modules included"

# 8. The kernel modules ship as a local pacman package that owns
#    /usr/lib/modules/<release>; userdata.img installs it with pacman at build
#    time, so a kernel update on the device is `pacman -U`, not an image rewrite.
MODULES_PKG="$DIST_DIR/$MODULES_PKG_NAME"
[[ -s "$MODULES_PKG" ]] || die "$MODULES_PKG_NAME is missing or empty"
bsdtar -tf "$MODULES_PKG" > "$TMP/pkg-members.txt" \
	|| die "$MODULES_PKG_NAME is not a readable package archive"
grep -qx "usr/lib/modules/$KREL/modules.dep" "$TMP/pkg-members.txt" \
	|| die "$MODULES_PKG_NAME lacks usr/lib/modules/$KREL/modules.dep"
grep -qE "usr/lib/modules/$KREL/(build|source)$" "$TMP/pkg-members.txt" \
	&& die "$MODULES_PKG_NAME must not ship the build/source symlinks"
bsdtar -xOf "$MODULES_PKG" .PKGINFO > "$TMP/PKGINFO" \
	|| die "$MODULES_PKG_NAME has no .PKGINFO"
for field in "pkgname = $MODULES_PKGNAME" \
	"pkgbase = $MODULES_PKGNAME" \
	"pkgver = $(sed 's/-/./g' <<<"$KREL")-" \
	"arch = aarch64"; do
	grep -qF "$field" "$TMP/PKGINFO" \
		|| die "$MODULES_PKG_NAME .PKGINFO lacks '$field'"
done
grep -qx '\.PKGINFO' <(head -n 1 "$TMP/pkg-members.txt") \
	|| die "$MODULES_PKG_NAME must start with .PKGINFO"
PKG_RELEASE_COUNT=$(grep -c "^usr/lib/modules/$KREL/" "$TMP/pkg-members.txt" || true)
[[ "$PKG_RELEASE_COUNT" -gt 1000 ]] \
	|| die "$MODULES_PKG_NAME carries only $PKG_RELEASE_COUNT module entries"
ok "$MODULES_PKG_NAME is a pacman package with /$KREL ($PKG_RELEASE_COUNT entries)"

# 9. AVB chain over the final on-disk images.
( cd "$DIST_DIR" && avbtool verify_image --image "$VBMETA_NAME" \
	--follow_chain_partitions ) > "$TMP/avb.txt" 2>&1 \
	|| { tail -n 20 "$TMP/avb.txt" >&2; die "AVB chain verification failed"; }
ok "AVB chain verification"

printf '[verify] all checks passed\n'
